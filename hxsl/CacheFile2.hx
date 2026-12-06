package hxsl;

#if (sys || nodejs)

private typedef DumpNode = { name : String, count: Int, children : Array<DumpNode> };

@:structInit
private class ShaderListInfo {
	public var name : String;
	public var p : Int;
	public var constBits : Int;
}

@:access(hxsl.CacheFile2)
class CacheFile2Loader {
	var cache : CacheFile2;

	// Input from file
	public var lkInfos : Array<{ name : String, vars : Array<hxsl.Output> }> = [];
	public var bcMap : Map<String, { sign : String, params : hxsl.Cache.BatchInstanceParams }> = [];
	public var rtInfosDefault : Array<{ sign : String, sl : Array<ShaderListInfo> }> = [];
	public var rtInfosBatch : Array<{ sign : String, sl : Array<ShaderListInfo> }> = [];
	public var rtInfosCompute : Array<{ sign : String, sl : Array<ShaderListInfo> }> = [];
	public var bfMap : Map<Int, hxd.BufferFormat> = [];

	// Tmp used by run
	var onDone : Void -> Void;
	var ssMap : Map<String, SharedShader> = [];
	var slistsDefault : Array<{ sign : String, sl : ShaderList }> = [];
	var slistsBatch : Array<ShaderList> = [];
	var slistsCompute : Array<ShaderList> = [];
	var rtMap : Map<String, { rt : RuntimeShader, sl : hxsl.ShaderList }> = [];
	var linked = 0;
	#if heaps_mt_hxsl_cache
	var event : haxe.MainLoop.MainEvent = null;
	var workMutex : sys.thread.Mutex;
	var jobs : Array<{ sl : ShaderList, mode : RuntimeShader.LinkMode, sign : String }>;
	var jobIndex = 0;
	var jobsPhase = 0;
	var running = 0;
	var threads = 0;
	var aborted = false;
	var psoMutex : sys.thread.Mutex;
	var psoQueue : Array<RuntimeShader> = [];
	var psoIndex = 0;
	var psoThreads = 0;
	var psoRunning = 0;
	var linkDone = false;
	#end

	public function new( cache : CacheFile2 ) {
		this.cache = cache;
	}

	public function run( onDone : Void -> Void ) {
		this.onDone = onDone;

		// Shadergraph might need engine to make Texture
		var engine = h3d.Engine.getCurrent();
		if( engine?.mem != null ) {
			runOnEngineReady();
		} else {
			var waitEvent : haxe.MainLoop.MainEvent = null;
			waitEvent = haxe.MainLoop.add(function() {
				var engine = h3d.Engine.getCurrent();
				if( engine?.mem == null )
					return;
				waitEvent.stop();
				runOnEngineReady();
			});
		}
	}

	function runOnEngineReady() {
		// Build ShaderLinker
		for( lk in lkInfos ) {
			var shader = cache.getLinkShader(lk.vars);
			ssMap.set(lk.name, @:privateAccess shader.shader);
		}

		// Build ShaderList Default
		for( rtInfo in rtInfosDefault ) {
			var sl = makeShaderList(rtInfo.sl, Default);
			if( sl != null ) {
				slistsDefault.push({ sign : rtInfo.sign, sl : sl });
			}
		}

		// Build ShaderList Compute
		for( rtInfo in rtInfosCompute ) {
			var sl = makeShaderList(rtInfo.sl, Compute);
			if( sl != null ) {
				slistsCompute.push(sl);
			}
		}

		#if heaps_mt_hxsl_cache
		workMutex = new sys.thread.Mutex();
		jobs = [for( l in slistsDefault ) { sl : l.sl, mode : Default, sign : l.sign }];
		for( sl in slistsCompute )
			jobs.push({ sl : sl, mode : Compute, sign : null });
		var count = jobs.length == 0 && rtInfosBatch.length == 0 ? 0 : hxd.Math.imax(1, CacheFile2.LINK_THREADS);
		threads = count;
		running = count;
		psoMutex = new sys.thread.Mutex();
		psoThreads = count == 0 ? 0 : CacheFile2.PSO_THREADS;
		// link threads join the pipelines threads once linking is done
		psoRunning = psoThreads == 0 ? 0 : psoThreads + count;
		for( i in 0...count ) {
			var t = sys.thread.Thread.create(workerLoop);
			t.name = "CacheFile2Loader";
		}
		for( i in 0...psoThreads ) {
			var t = sys.thread.Thread.create(psoLoop);
			t.name = "CacheFile2Pipelines";
		}
		event = haxe.MainLoop.add(update);
		#else
		cache.preloading = true;
		for( l in slistsDefault ) {
			var rts = link(l.sl, Default);
			if( rts != null )
				rtMap.set(l.sign, { rt : rts, sl : l.sl });
		}
		for( sl in slistsCompute )
			link(sl, Compute);
		buildBatchShaders();
		for( sl in slistsBatch )
			link(sl, Batch);
		cache.preloading = false;
		if( this.onDone != null )
			this.onDone();
		#end
	}

	function link( sl : ShaderList, mode : RuntimeShader.LinkMode ) {
		if( CacheFile2.onPreloadProgress != null ) {
			var total = rtInfosDefault.length + rtInfosBatch.length + rtInfosCompute.length;
			#if heaps_mt_hxsl_cache
			workMutex.acquire();
			var n = ++linked;
			workMutex.release();
			#else
			var n = ++linked;
			#end
			CacheFile2.onPreloadProgress(n, total);
		}
		var rts = try cache.link(sl, mode) catch( e ) {
			Sys.println("[CacheFile2] Failed to link " + [for( s in sl ) @:privateAccess (s.shader.data.name + "," + s.priority + "," + s.constBits)].join(":"));
			return null;
		}
		#if heaps_mt_hxsl_cache
		var pipelines = psoThreads == 0;
		#else
		var pipelines = true;
		#end
		try h3d.Engine.getCurrent()?.driver?.warmupShader(rts, true, pipelines) catch( e ) {
			Sys.println("[CacheFile2] Failed to compile " + [for( s in sl ) @:privateAccess (s.shader.data.name + "," + s.priority + "," + s.constBits)].join(":"));
			return rts;
		}
		#if heaps_mt_hxsl_cache
		if( !pipelines ) {
			psoMutex.acquire();
			psoQueue.push(rts);
			psoMutex.release();
		}
		#end
		return rts;
	}

	#if heaps_mt_hxsl_cache
	function workerLoop() {
		linkLoop();
		if( psoThreads > 0 )
			psoLoop();
	}

	function linkLoop() {
		var phase = 0;
		while( phase < 2 ) {
			workMutex.acquire();
			if( aborted ) {
				// still counted in the phase it has not finished
				if( jobsPhase == phase ) running--;
				workMutex.release();
				return;
			}
			var job = null;
			if( jobsPhase == phase ) {
				if( jobIndex < jobs.length )
					job = jobs[jobIndex++];
				else {
					running--;
					phase++;
				}
			}
			workMutex.release();
			if( job == null ) {
				if( phase < 2 && jobsPhase < phase )
					Sys.sleep(0.005);
				continue;
			}
			try {
				var rts = link(job.sl, job.mode);
				if( rts != null && job.sign != null ) {
					workMutex.acquire();
					rtMap.set(job.sign, { rt : rts, sl : job.sl });
					workMutex.release();
				}
			} catch( e ) {
				Sys.println("[CacheFile2] Preload aborted: " + e.toString());
				workMutex.acquire();
				aborted = true;
				running--;
				workMutex.release();
				return;
			}
		}
	}

	function psoLoop() {
		var driver = h3d.Engine.getCurrent()?.driver;
		while( true ) {
			psoMutex.acquire();
			var rt = psoIndex < psoQueue.length ? psoQueue[psoIndex++] : null;
			var done = rt == null && linkDone;
			if( done )
				psoRunning--;
			psoMutex.release();
			if( done )
				return;
			if( rt == null ) {
				Sys.sleep(0.002);
				continue;
			}
			try driver?.warmupShader(rt, false, true) catch( e ) {
				Sys.println("[CacheFile2] Failed to create pipelines for " + rt.spec.signature + ": " + e.toString());
			}
		}
	}

	function update() {
		workMutex.acquire();
		var busy = running > 0;
		workMutex.release();
		if( busy )
			return;
		if( jobsPhase == 0 && !aborted && threads > 0 ) {
			buildBatchShaders();
			workMutex.acquire();
			jobs = [for( sl in slistsBatch ) { sl : sl, mode : Batch, sign : null }];
			jobIndex = 0;
			running = threads;
			jobsPhase = 1;
			workMutex.release();
			return;
		}
		psoMutex.acquire();
		linkDone = true;
		busy = psoRunning > 0;
		psoMutex.release();
		if( busy )
			return;
		psoQueue = null;
		if( this.onDone != null )
			this.onDone();
		event.stop();
		event = null;
	}
	#end

	function buildBatchShaders() {
		for( rtInfo in rtInfosBatch ) {
			var sl = makeShaderList(rtInfo.sl, Batch);
			if( sl != null ) {
				slistsBatch.push(sl);
			}
		}
	}

	function makeShaderList( slinfos : Array<ShaderListInfo>, mode : RuntimeShader.LinkMode ) {
		var sl = null;
		var i = slinfos.length;
		while( i > 0 ) {
			i--;
			var slinfo = slinfos[i];
			var name = slinfo.name;
			var priority = slinfo.p;
			var constBits = slinfo.constBits;
			var ssd = ssMap.get(name);
			if( ssd == null && mode == Batch ) {
				var bcinfo = bcMap.get(name);
				if( bcinfo != null ) {
					var rts = rtMap.get(bcinfo.sign);
					if( rts == null ) {
						cache.log("Base shader not found for " + name);
						sl = null;
						break;
					}
					var b = try cache.makeBatchShader(rts.rt, rts.sl.next, bcinfo.params) catch( e ) {
						Sys.println('[CacheFile2] Can\'t make batch shader $name: ' + e.toString());
						sl = null;
						break;
					}
					ssd = @:privateAccess b.shader;
				}
			}
			if( ssd == null ) {
				var sd = resolveShader(name);
				if( sd == null ) {
					cache.log("Missing shader " + name);
					sl = null;
					break;
				}
				ssd = @:privateAccess sd.shader;
				ssMap.set(name, ssd);
			}
			// Remap constBits based on BufferFormat
			var remapFailed = false;
			var c = ssd.consts;
			while( c != null ) {
				switch( c.v.type ) {
				case TBuffer(_, _, _):
					var bits = (constBits >>> c.pos) & ((1 << c.bits) - 1);
					var fmt = bfMap.get(bits);
					if( fmt == null ) {
						remapFailed = true;
						break;
					}
					constBits ^= bits << c.pos;
					constBits |= fmt.uid << c.pos;
				default:
				}
				c = c.next;
			}
			if( remapFailed ) {
				cache.log('Remap BufferFormat failed $name(${StringTools.hex(constBits)})');
				sl = null;
				break;
			}
			var s = Type.createEmptyInstance(hxsl.Shader);
			@:privateAccess {
				s.priority = priority;
				s.constBits = constBits;
				s.shader = ssd;
				try {
					s.instance = ssd.getInstance(constBits);
				} catch( e ) {
					cache.log('Can\'t instance shader $name(${StringTools.hex(constBits)}): ' + e.toString());
					sl = null;
					break;
				}
			}
			sl = new ShaderList(s, sl);
		}
		return sl;
	}

	function resolveShader( name : String ) : hxsl.Shader {
		if ( StringTools.endsWith(name, ".shgraph") ) {
			#if hide
			var shgraph : hrt.shgraph.ShaderGraph = try cast hxd.res.Loader.currentInstance.load(name).toPrefab().load() catch( e : hxd.res.NotFound ) null;
			if (shgraph == null)
				return null;
			// no param init : it would load the textures
			return new hxsl.DynamicShader(shgraph.compile({}).shader);
			#else
			return null;
			#end
		}
		var cl = Type.resolveClass(name);
		if( cl == null )
			return null;
		var shader : hxsl.Shader = Type.createEmptyInstance(cl);
		@:privateAccess shader.initialize();
		return shader;
	}
}

/**
	Similar to CacheFile, but save only platform-independent RuntimeShader data (shader list).
**/
class CacheFile2 extends Cache {
	static var DEBUG : Bool = false;
	static var LOAD_TIME : Float = 0.0;
	public static var VERSION = 1;
	public static var onPreloadProgress : (linked : Int, total : Int) -> Void;
	#if heaps_mt_hxsl_cache
	public static var LINK_THREADS = 1;
	public static var PSO_THREADS = 1;
	#end

	var file : String;
	var outFile : String;
	public var allowSave : Bool;

	var isLoading : Bool = false;
	var isDirty(default, set) : Bool = false;
	var compiledWhileLoading : Bool = false;
	#if !heaps_mt_hxsl_cache
	var preloading : Bool = false;
	#end
	var runtimesDefault : Array<RuntimeShader> = [];
	var runtimesBatch : Array<RuntimeShader> = [];
	var runtimesCompute : Array<RuntimeShader> = [];
	var linkers : Array<{ name : String, vars : Array<hxsl.Output> }> = [];
	var batchers : Array<{ name : String, rt : RuntimeShader, params : hxsl.Cache.BatchInstanceParams }> = [];
	#if heaps_mt_hxsl_cache
	var rtMutex : sys.thread.Mutex;
	#end

	public function new( file : String, allowSave : Bool, ?outFile : String ) {
		super();
		this.file = file;
		this.outFile = outFile != null ? outFile : file;
		this.allowSave = allowSave;
		#if heaps_mt_hxsl_cache
		rtMutex = new sys.thread.Mutex();
		#end
		#if !shader_debug_dump
		load();
		#end
	}

	var saveTimer : haxe.Timer;
	var refKeys : Map<String, Bool>;
	function set_isDirty( b : Bool ) {
		if( isLoading )
			return isDirty;
		if( allowSave && b ) {
			if( saveTimer != null )
				saveTimer.stop();
			saveTimer = haxe.Timer.delay(() -> { saveTimer = null; saveIfModified(); }, 1000);
		}
		return isDirty = b;
	}

	override function createLinkShader( key : String, vars : Array<hxsl.Output>, vertexOutputName ) {
		var shader = super.createLinkShader(key, vars, vertexOutputName);
		var name = shader.data.name;
		linkers.push({ name : name, vars : vars.copy() });
		return shader;
	}

	override function createBatchShader( rt, shaders, params ) {
		var b = super.createBatchShader(rt, shaders, params);
		var name = b.shader.data.name;
		batchers.push({ name : name, rt : rt, params : params });
		return b;
	}

	override function compileRuntimeShader( shaders : hxsl.ShaderList, mode ) {
		var rt = super.compileRuntimeShader(shaders, mode);
		if( !isLoading ) {
			log("Compiled runtime shader (" + mode.getName() + "): " + rt.spec.signature + ":" + [for( inst in rt.spec.instances ) @:privateAccess inst.shader.data.name +'@${inst.bits}'].join(":"));
		}
		#if heaps_mt_hxsl_cache
		var acquired = false;
		if( isLoading ) {
			rtMutex.acquire();
			acquired = true;
			// Compiled outside of the preload, would be lost since isDirty is ignored while loading
			if( sys.thread.Thread.current() == sys.thread.Thread.main() )
				compiledWhileLoading = true;
		}
		#else
		if( isLoading && !preloading )
			compiledWhileLoading = true;
		#end
		switch( mode ) {
		case Default: runtimesDefault.push(rt);
		case Batch: runtimesBatch.push(rt);
		case Compute: runtimesCompute.push(rt);
		}
		isDirty = true;
		#if heaps_mt_hxsl_cache
		if( acquired )
			rtMutex.release();
		#end
		return rt;
	}

	inline function log( str : String ) {
		if( DEBUG )
			Sys.println("[CacheFile2] " + str);
	}

	function load() {
		isLoading = true;

		var shaderCache = @:privateAccess h3d.impl.Driver.SHADER_CACHE;
		if( shaderCache != null )
			@:privateAccess shaderCache.suspendSave = true;

		var tLoadStart = haxe.Timer.stamp();
		var loader = new CacheFile2Loader(this);

		var refInLocal = false;
		if( outFile == file )
			loadFile(loader, file);
		else {
			refKeys = [];
			loadFile(loader, file, k -> refKeys.set(k, true));
			try {
				loadFile(loader, outFile, k -> if( refKeys.exists(k) ) refInLocal = true);
			} catch( e : Dynamic ) {
				// ignore errors for local files
			}
		}

		loader.run(function() {
			var tLoadEnd = haxe.Timer.stamp();
			var dt = tLoadEnd - tLoadStart;
			CacheFile2.LOAD_TIME = dt;
			log('${runtimesDefault.length + runtimesBatch.length} shaders loaded in ${hxd.Math.fmt(dt)}s');
			isLoading = false;
			// refInLocal : local file from an older version, holding a copy of the reference, rewrite it without it
			if( compiledWhileLoading || refInLocal )
				isDirty = true;
			if( shaderCache != null ) {
				@:privateAccess shaderCache.suspendSave = false;
				if( shaderCache.allowSave )
					shaderCache.save();
			}
		});
	}

	static function loadFile( loader : CacheFile2Loader, file : String, ?onKey : String -> Void ) : Bool {
		if( !sys.FileSystem.exists(file) ) {
			return false;
		}

		var f = new haxe.io.BytesInput(sys.io.File.getBytes(file));

		inline function readLine() {
			return f.position < f.length ? f.readLine() : "";
		}

		var magic = readLine();
		if( magic != 'CF2-$VERSION' ) {
			f.close();
			return false;
		}

		while( true ) {
			var line = readLine();
			if( line.length == 0 )
				break;
			var lkinfo = line.split(";");
			if( lkinfo.length < 2 )
				continue;
			var name = lkinfo[0];
			var vars = haxe.Unserializer.run(lkinfo[1]);
			loader.lkInfos.push({ name : name, vars : vars });
			if( onKey != null ) onKey("L" + name);
		}

		while( true ) {
			var line = readLine();
			if( line.length == 0 )
				break;
			var bcinfo = line.split(";");
			if( bcinfo.length < 3 )
				continue;
			var name = bcinfo[0];
			var sign = bcinfo[1];
			var forced = [];
			for( s in bcinfo[2].split(":") ) {
				if( s.length == 0 )
					break;
				var v = s.split("=");
				forced.push({ shader : v[0], params : v[1].split(",")});
			}
			var params = forced.length == 0 ? null : new hxsl.Cache.BatchInstanceParams(forced);
			loader.bcMap.set(name, { sign : sign, params : params });
			if( onKey != null ) onKey("B" + name);
		}

		var mode : RuntimeShader.LinkMode = Default;
		while( true ) {
			var line = readLine();
			if( line.length == 0 ) {
				switch( mode ) {
				case Default:
					mode = Batch;
					continue;
				case Batch:
					mode = Compute;
					continue;
				case Compute:
				}
				break;
			}
			// Reconstruct ShaderList
			var sl : Array<ShaderListInfo> = [];
			var parts = line.split(";");
			var sign = parts[0];
			var slinfos = parts[1].split(":");
			for( part in slinfos ) {
				var slinfo = part.split(",");
				if( slinfo.length < 3 )
					continue;
				var name = slinfo[0];
				var priority = Std.parseInt(slinfo[1]);
				var constBits = Std.parseInt(slinfo[2]);
				sl.push({ name : name, p : priority, constBits : constBits });
			}
			if( sl.length != 0 ) {
				if( onKey != null ) onKey(mode.getName() + sign);
				switch( mode ) {
				case Default: loader.rtInfosDefault.push({ sign : sign, sl : sl });
				case Batch: loader.rtInfosBatch.push({ sign : sign, sl : sl });
				case Compute: loader.rtInfosCompute.push({ sign : sign, sl : sl });
				}
			}
		}

		while( true ) {
			var line = readLine();
			if( line.length == 0 )
				break;
			var bfinfo = line.split(";");
			if( bfinfo.length < 2 )
				continue;
			var uid = Std.parseInt(bfinfo[0]);
			var inputs : Array<hxd.BufferFormat.BufferInput> = [];
			var inputInfos = bfinfo[1].split(":");
			for( part in inputInfos ) {
				var iinfo = part.split(",");
				if( iinfo.length < 3 )
					continue;
				var name = iinfo[0];
				var type = hxd.BufferFormat.InputFormat.fromInt(Std.parseInt(iinfo[1]));
				var precision = hxd.BufferFormat.Precision.fromInt(Std.parseInt(iinfo[2]));
				inputs.push({ name : name, type : type, precision : precision });
			}
			var format = hxd.BufferFormat.make(inputs);
			loader.bfMap.set(uid, format);
		}

		f.close();
		return true;
	}

	public function saveIfModified() {
		if( this.isDirty ) {
			this.isDirty = false;
			#if !shader_debug_dump
			_save();
			#end
		}
	}

	public function dump(path: String, withCode : Bool=false) {
		function addChild( parent : DumpNode, name : String ) : DumpNode {
			for(child in parent.children) {
				if( child.name == name ) {
					child.count++;
					return child;
				}
			}
			var child = { name : name, count: 1, children : [] };
			parent.children.push(child);
			return child;
		}

		var root : DumpNode = { name : "shaders", count: 1, children : [] };
		var stats = new Map<String, { name: String, count: Int }>();
		var duplicates = new Map<String, Int>();
		var variants = new Map<String, Map<Int, Bool>>();
		var allShaders : Array<{ instances : Array<String>, count : Int }> = [];
		var codedump = [];
		var printer = new hxsl.Printer();

		function collect( label : String, list : Array<RuntimeShader> ) {
			if(withCode)
				codedump.push("=== " + label + " (" + list.length + ") ===");
			for( rt in list ) {
				var n = root;
				var instNames = [];
				var count = rt.spec.instances.length;
				for( i in 0...count ) {
					var inst = rt.spec.instances[count - i - 1];
					var baseName = @:privateAccess inst.shader.data.name;
					if(baseName.indexOf("shaderLinker") == 0)
						continue;
					if( !variants.exists(baseName) )
						variants.set(baseName, new Map());
					variants.get(baseName).set(inst.bits, true);

					var name = inst.bits != 0 ? baseName + ":" + inst.bits : baseName;
					if(stats.exists(name)) {
						var s = stats.get(name);
						s.count++;
					} else
						stats.set(name, { name : name, count : 1 });
					n = addChild(n, name);
					instNames.push(name);
				}
				if( instNames.length > 0 ) {
					allShaders.push({ instances : instNames, count : rt.spec.instances.length });
					var counts = new Map<String, Int>();
					for( n in instNames )
						counts.set(n, (counts.exists(n) ? counts.get(n) : 0) + 1);
					for( n => c in counts )
						if( c > 1 )
							duplicates.set(n, (duplicates.exists(n) ? duplicates.get(n) : 0) + 1);
				}

				if(withCode) {
					codedump.push(StringTools.rpad("", "-", 40));
					codedump.push(rt.spec.signature);
					for( inst in rt.spec.instances )
						codedump.push("  " + @:privateAccess inst.shader.data.name + "(bits=" + inst.bits + ")");
					if( rt.vertex != null && rt.vertex.data != null ) {
						codedump.push("// --- vertex ---");
						codedump.push(rt.vertex.code ?? printer.shaderString(rt.vertex.data));
						codedump.push("\n");
					}
					if( rt.fragment != null && rt.fragment.data != null ) {
						codedump.push("// --- fragment ---");
						codedump.push(rt.fragment.code ?? printer.shaderString(rt.fragment.data));
						codedump.push("\n");
					}
					codedump.push("\n\n");
				}
			}
		}
		collect("Default", runtimesDefault);
		collect("Batch", runtimesBatch);
		collect("Compute", runtimesCompute);

		var out = [];
		out.push("--------------------------------");
		out.push("# Stats");
		var statLines = [for(k => v in stats) v];
		statLines.sort((s1, s2) -> {
			return Reflect.compare(s2.count, s1.count);
		});
		for( s in statLines ) {
			out.push(StringTools.rpad(Std.string(s.count), " ", 8) + "| " + s.name);
		}
		out.push("\n\n");

		out.push("--------------------------------");
		out.push("# Duplicates");
		var dupLines = [for(k => v in duplicates) { name: k, count: v }];
		dupLines.sort((a, b) -> Reflect.compare(b.count, a.count));
		if( dupLines.length == 0 )
			out.push("none");
		else
			for( d in dupLines )
				out.push(StringTools.rpad(Std.string(d.count), " ", 8) + "| " + d.name);
		out.push("\n\n");

		out.push("--------------------------------");
		out.push("# Variants");
		var variantLines = [for(k => v in variants) { name: k, bits: [for(b in v.keys()) b] }];
		variantLines = variantLines.filter(v -> v.bits.length > 1);
		variantLines.sort((a, b) -> Reflect.compare(b.bits.length, a.bits.length));
		if( variantLines.length == 0 )
			out.push("none");
		else
			for( v in variantLines ) {
				v.bits.sort(Reflect.compare);
				out.push(v.name);
				for( b in v.bits )
					out.push("    " + b);
			}
		out.push("\n\n");

		out.push("--------------------------------");
		out.push("# Shader trees");
		function dumpRec( node : DumpNode, indent : String ) {
			out.push(indent + node.name);
			for( child in node.children )
				dumpRec(child, indent + "    ");
		}
		for( child in root.children )
			dumpRec(child, "");
		out.push("\n\n");

		if(withCode) {
			out.push("--------------------------------");
			out.push("# Shader code");
			out.push(codedump.join("\n"));
		}
		sys.io.File.saveContent(path, out.join("\n"));
	}

	function _save() {
		var out = new haxe.io.BytesOutput();
		out.writeString('CF2-$VERSION\n', UTF8);
		inline function isRef( key : String ) return refKeys != null && refKeys.exists(key);

		linkers.sort((l1, l2) -> Reflect.compare(l1.name, l2.name));
		for( lk in linkers ) {
			if( isRef("L" + lk.name) )
				continue;
			var serializer = new haxe.Serializer();
			serializer.useCache = true;
			serializer.useEnumIndex = true;
			serializer.serialize(lk.vars);
			out.writeString('${lk.name};${serializer.toString()}\n');
		}
		out.writeString("\n");

		batchers.sort((b1, b2) -> Reflect.compare(b1.name, b2.name));
		for( bc in batchers ) {
			var name = bc.name;
			if( isRef("B" + name) )
				continue;
			var slsign = bc.rt.spec.signature;
			var params = bc.params == null ? [] : [for( s in @:privateAccess bc.params.forcedPerInstance ) s.shader+"="+s.params.join(",")];
			out.writeString('${name};${slsign};${params.join(":")}\n');
		}
		out.writeString("\n");

		runtimesDefault.sort((rt1, rt2) -> Reflect.compare(rt1.spec.signature, rt2.spec.signature));
		runtimesBatch.sort((rt1, rt2) -> Reflect.compare(rt1.spec.signature, rt2.spec.signature));
		runtimesCompute.sort((rt1, rt2) -> Reflect.compare(rt1.spec.signature, rt2.spec.signature));
		var formatRemap : Map<Int, hxd.BufferFormat> = [];
		function collectRemapConstBits( ssd : SharedShader, constBits : Int ) {
			var c = ssd.consts;
			while( c != null ) {
				switch( c.v.type ) {
				case TBuffer(_, _, _):
					var bits = (constBits >>> c.pos) & ((1 << c.bits) - 1);
					var fmt = hxd.BufferFormat.fromID(bits);
					formatRemap.set(bits, fmt);
				default:
				}
				c = c.next;
			}
			return constBits;
		}
		function writeRtArr( rtArr : Array<RuntimeShader>, mode : RuntimeShader.LinkMode ) {
			var b = new StringBuf();
			var prefix = mode.getName();
			for( rt in rtArr ) {
				if( rt.spec.instances.length == 0 || isRef(prefix + rt.spec.signature) )
					continue;
				b.add(rt.spec.signature);
				b.addChar(";".code);
				for( inst in rt.spec.instances ) {
					b.add(@:privateAccess inst.shader.data.name);
					b.addChar(",".code);
					b.add(inst.index);
					b.addChar(",".code);
					b.add(inst.bits);
					b.addChar(":".code);
					collectRemapConstBits(inst.shader, inst.bits);
				}
				b.addChar("\n".code);
			}
			b.addChar("\n".code);
			out.writeString(b.toString());
		}
		// Batch should be after Default for reconstruction
		writeRtArr(runtimesDefault, Default);
		writeRtArr(runtimesBatch, Batch);
		writeRtArr(runtimesCompute, Compute);

		var formats = [ for( uid => v in formatRemap ) { uid : uid, format : [for( i in v.getInputs() ) '${i.name},${i.type.toInt()},${i.precision.toInt()}'].join(":") } ];
		formats.sort((f1, f2) -> Reflect.compare(f1.format, f2.format));
		for( f in formats ) {
			out.writeString('${f.uid};${f.format}\n');
		}
		out.writeString("\n");

		sys.io.File.saveBytes(outFile, out.getBytes());
		log("Cache file saved to " + outFile);
	}
}

#end
