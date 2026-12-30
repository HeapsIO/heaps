package hxd.fs;

#if (sys || nodejs)

typedef ConvertConfig = {
	var obj : Dynamic;
	var rules : Array<ConvertRule>;
}

typedef ConvertRule = { pt : ConvertPattern, cmd : ConvertCommand, priority : Int, version : Int, replaceExt : Bool };

enum ConvertPattern {
	Filename( name : String );
	Regexp( r : EReg );
	Ext( e : String );
	Exts( e : Array<String> );
	Wildcard;
}

typedef ConvertCommand = {
	conv : Array<Convert>,
	?params : Dynamic,
	?paramsStr : String,
	?then : ConvertCommand
}

typedef ConvertCacheItem = {
	out : String,
	ver : Null<Int>,
	time : Int,
	size : Int,
	hash : String,
	localParamsHash : Null<String>,
	localContextJson : Null<String>,
}

class FileConverter {

	// Date implementation has a second resolution on some platforms.
	public static final FILE_TIME_PRECISION = 1000;
	public static var CACHE_SAVE_MAX_PENDING = 50;
	/** Cache save delay in seconds. If > 0, call flushCache() before exit. **/
	public static var CACHE_SAVE_DELAY = 0.;

	public var configuration(default,null) : String;

	var baseDir : String;
	var tmpDir : String;
	var configs : Map<String,ConvertConfig> = new Map();
	var defaultConfig : ConvertConfig;
	var cache : Map<String,Array<ConvertCacheItem>>;
	var cacheTime : Float;
	var cacheChanges : Array<{ file : String, item : ConvertCacheItem }> = [];
	var cacheSaveScheduled : Bool = false;

	static var extraConfigs:Array<Dynamic> = [];

	/**
		Add extra convert configuration. Should be props.json-compatible structure.
		Can be used to add or override converts that are enabled by default.
		Sample code of Convert registration and enabling it by default:
		```haxe
		// Register Convert
		static var _ = hxd.fs.Convert.register(new MyFancyConvert());
		// Enable it
		static var __ = hxd.fs.FileConverter.addConfig({
			"fs.convert": {
				// Converts are identified by output extension of Convert.
				"origext": { convert: "fancyext", priority: 0 },
				// Shorter declaration with default priority 0:
				"otherext": "fancyext"
			}
		});
		```
	**/
	public static function addConfig(conf:Dynamic) {
		extraConfigs.push(conf);
		return conf;
	}

	static function sha1( bytes : haxe.io.Bytes ) : String {
		#if nodejs
		return js.node.Crypto.createHash("sha1").update(js.node.Buffer.hxFromBytes(bytes)).digest("hex");
		#else
		return haxe.crypto.Sha1.make(bytes).toHex();
		#end
	}

	public function new(baseDir,configuration) {
		this.baseDir = baseDir;
		this.configuration = configuration;
		tmpDir = ".tmp/";
		// this is the default converts config, it can be override in per-directory props.json
		var defaultCfg : Dynamic = {
			"fs.convert" : {
				"fbx" : { "convert" : "hmd", "priority" : -1 },
				"fnt" : { "convert" : "bfnt", "priority" : -1 },
				"svg" : { "convert" : "png", "priority" : -1 }
			}
		};
		for ( conf in extraConfigs ) {
			defaultCfg = mergeRec(defaultCfg, conf);
		}
		defaultConfig = makeConfig(defaultCfg);
	}

	public dynamic function onConvert( c : Convert ) {
	}

	function makeConfig( obj : Dynamic ) {
		var cfg : ConvertConfig = {
			obj : obj,
			rules : []
		};
		var versions : Map<String, Int>= [];
		var ver = Reflect.field(obj,"fs.convertVersion");
		if ( ver != null )
			for( f in Reflect.fields(ver) )
				versions.set(f, Reflect.field(ver, f));
		var def = Reflect.field(obj,"fs.convert");
		var conf = Reflect.field(obj,"fs.convert."+configuration);
		var merge = mergeRec(def, conf);
		var sameOut = new Map<String,Array<ConvertRule>>();
		for( f in Reflect.fields(merge) ) {
			var v : Dynamic = Reflect.field(merge,f);
			var cmd = makeCommmand(v);
			var pt = if( f.charCodeAt(0) == "^".code ) {
				f = f.split("\\/").join("/").split("/").join("\\/");
				Regexp(new EReg(f,"i"));
			} else if( ~/^[a-zA-Z0-9,]+$/.match(f) ) {
				var el = f.toLowerCase().split(",");
				el.length == 1 ? Ext(el[0]) : Exts(el);
			} else if( f == "*" )
				Wildcard;
			else
				Filename(f);
			var destExt = v is String ? v : v.convert;
			var version = versions.get(destExt) ?? 0;
			var rule = { pt : pt, cmd : cmd.cmd, priority : cmd.priority, version : version, replaceExt : pt.match(Ext(_)) };
			cfg.rules.push(rule);
			if( rule.replaceExt && cmd.cmd.paramsStr == null && cmd.cmd.then == null ) {
				var a = sameOut.get(destExt);
				if( a == null ) sameOut.set(destExt, a = []);
				a.push(rule);
			}
		}
		// keep the source extension when several extensions are converted to the same output (X.fx and X.prefab)
		for( a in sameOut )
			if( a.length > 1 )
				for( r in a ) r.replaceExt = false;
		cfg.rules.sort(sortByRulePiority);
		return cfg;
	}

	static function sortByRulePiority( r1 : ConvertRule, r2 : ConvertRule ) {
		if( r1.priority != r2.priority )
			return r2.priority - r1.priority;
		return r1.pt.getIndex() - r2.pt.getIndex();
	}

	static function statTimeAndSize( path : String ) {
		var s = sys.FileSystem.stat(path);
		return {
			time : hxd.Math.max(s.mtime.getTime(), s.ctime.getTime()),
			size : s.size,
		};
	}

	function loadConvert( name : String ) {
		if( name == "none" ) return null;
		var c = @:privateAccess Convert.converts.get(name);
		if( c == null ) throw "No convert has been registered with name/extension '"+name+"'";
		return c;
	}

	function makeCommmand( obj : Dynamic ) : { cmd : ConvertCommand, priority : Int } {
		if( obj is String )
			return { cmd : { conv : loadConvert(obj) }, priority : 0 };
		if( obj.convert == null )
			throw "Missing 'convert' in "+obj;
		var cmd : ConvertCommand = { conv : loadConvert(obj.convert) };
		var priority = 0;
		for( f in Reflect.fields(obj) ) {
			var value : Dynamic = Reflect.field(obj,f);
			switch( f ) {
			case "convert": //
			case "then": cmd.then = makeCommmand(value).cmd;
			case "priority": priority = value;
			default:
				if( cmd.params == null ) cmd.params = {};
				Reflect.setField(cmd.params, f, value);
			}
		}
		if( cmd.params != null )
			cmd.paramsStr = formatValue(cmd.params);
		return { cmd : cmd, priority : priority };
	}

	function formatValue( v : Dynamic ) : String {
		if( !Reflect.isObject(v) )
			return Std.string(v);
		if( v is String )
			return v;
		if( v is Array ) {
			var a : Array<Dynamic> = v;
			var s = "[";
			var first = true;
			for( v in a ) {
				s += first?"":",";
				first = false;
				s += formatValue(v);
			}
			return s + "]";
		}
		if( v is haxe.ds.StringMap ) {
			var m : haxe.ds.StringMap<Dynamic> = v;
			var s = "[";
			var first = true;
			var keys = [for( k in m.keys() ) k];
			keys.sort(Reflect.compare);
			for( k in keys ) {
				s += first?"":",";
				first = false;
				s += k+"_"+formatValue(m.get(k));
			}
			return s + "]";
		}
		var fl = Reflect.fields(v);
		fl.sort(Reflect.compare);
		return [for( f in fl ) f+"_"+formatValue(Reflect.field(v,f))].join("_");
	}

	function mergeRec( a : Dynamic, b : Dynamic ) {
		if( b == null ) return a;
		if( a == null ) return b;
		var cp = {};
		for( f in Reflect.fields(a) ) {
			var va = Reflect.field(a,f);
			if( Reflect.hasField(b,f) ) {
				var vb = Reflect.field(b,f);
				if( Type.typeof(vb) == TObject && Type.typeof(va) == TObject ) vb = mergeRec(va,vb);
				Reflect.setField(cp,f,vb);
				continue;
			}
			Reflect.setField(cp,f,va);
		}
		for( f in Reflect.fields(b) )
			if( !Reflect.hasField(cp,f) )
				Reflect.setField(cp, f, Reflect.field(b,f));
		return cp;
	}

	function loadConfig( dir : String ) : ConvertConfig {
		return getConfig(configs, defaultConfig, dir, (parent, obj) -> {
			var fullObj = mergeRec(parent.obj, obj);
			return makeConfig(fullObj);
		});
	}

	function getConfig(cachedConfigs : Map<String, Dynamic>, defaultConfig : Dynamic, dir : String, loadConfig : (parent: Dynamic, obj: Dynamic) -> Dynamic, configName: String = "props.json") : Dynamic {
		var c = cachedConfigs.get(dir);
		if( c != null ) return c;
		var dirPos = dir.lastIndexOf("/");
		var parent = dir == "" ? defaultConfig : getConfig(cachedConfigs, defaultConfig, dirPos < 0 ? "" : dir.substr(0,dirPos), loadConfig, configName);
		var propsFile = (dir == "" ? baseDir : baseDir + dir + "/") +configName;
		if( !sys.FileSystem.exists(propsFile) ) {
			c = parent;
		} else {
			var content = sys.io.File.getContent(propsFile);
			var obj = try haxe.Json.parse(content) catch( e : Dynamic ) throw "Failed to parse "+propsFile+"("+e+")";
			c = loadConfig(parent, obj);
		}
		cachedConfigs.set(dir, c);
		return c;
	}

	function getConvertRule( path : String ) : ConvertRule {
		var dirPos = path.lastIndexOf("/");
		var cfg = loadConfig(dirPos < 0 ? "" : path.substr(0,dirPos));
		var name = dirPos < 0 ? path : path.substr(dirPos + 1);
		var ext = name.split(".").pop().toLowerCase();
		for( r in cfg.rules )
			switch( r.pt ) {
			case Filename(f): if( name == f || path == f ) return r;
			case Regexp(reg): if( reg.match(name) || reg.match(path) ) return r;
			case Ext(e): if( ext == e ) return r;
			case Exts(el): if( el.indexOf(ext) >= 0 ) return r;
			case Wildcard: return r;
			}
		return null;
	}

	public function run( e : LocalFileSystem.LocalEntry ) {
		if( e.originalFile == null )
			e.originalFile = e.file;
		else
			e.file = e.originalFile;
		if( e.isDirectory )
			return;
		var rule = getConvertRule(e.path);
		if( rule == null || rule.cmd.conv == null )
			return;
		e.file = e.file.substr(baseDir.length);
		runConvert(e, rule.cmd, rule.version, rule.replaceExt);
	}

	function runConvert( e : LocalFileSystem.LocalEntry, cmd : ConvertCommand, version : Int, replaceExt : Bool = false ) {
		var outFile = tmpDir;
		var ext = e.extension;
		if( replaceExt && cmd.paramsStr == null && cmd.then == null )
			outFile += e.path.substr(0, -(ext.length + 1));
		else
			outFile += e.path;
		if( cmd.paramsStr != null ) {
			var paramsStr = cmd.paramsStr;
			if( paramsStr.length > 40 )
				paramsStr = sha1(haxe.io.Bytes.ofString(paramsStr));
			outFile += "." + paramsStr;
		}
		var conv = null;
		for( c in cmd.conv )
			if( c.sourceExts == null || c.sourceExts.indexOf(ext) >= 0 ) {
				conv = c;
				break;
			}
		if( conv == null )
			throw "No converter is registered that can convert "+e.path+" to "+cmd.conv[0].destExt;
		if( conv.destExt == "dummy" ) {
			e.file = baseDir + tmpDir + ".dummy";
			if( !sys.FileSystem.exists(e.file) )
				sys.io.File.saveContent(e.file,"");
			return;
		}
		if( conv.destExt == "remove" ) {
			e.file = null;
			return;
		}
		outFile += "."+conv.destExt;
		var baseVersion = conv.version;
		@:privateAccess {
			conv.version = hxd.Math.imax(version, baseVersion);
			convertAndCache(e, outFile, conv, cmd.params);
			conv.version = baseVersion;
		}
		if( cmd.then != null ) {
			e.file = outFile;
			runConvert(e, cmd.then, version);
		}
		e.file = baseDir + outFile;
	}

	function convertAndCache( e : LocalFileSystem.LocalEntry, outFile : String, conv : Convert, params : Dynamic ) {
		var cacheFile = baseDir + tmpDir + "cache.dat";
		syncCache(false);
		var entry = cache.get(e.file);
		if( entry == null ) {
			entry = [];
			cache.set(e.file, entry);
		}
		var match = null;
		for( e in entry ) {
			if( e.out == outFile ) {
				match = e;
				if (match.ver == null) match.ver = 0;
				break;
			}
		}
		if( match == null ) {
			match = {
				out : outFile,
				time : 0,
				size : 0,
				hash : "",
				ver: conv.version,
				localParamsHash: null,
				localContextJson: null,
			};
			entry.push(match);
		}

		function saveCache() {
			cacheChanges.push({ file : e.file, item : match });
			#if macro
			// A macro has no event loop to run a delayed save, so the cache would never be written
			// and every compilation would convert every resource again.
			syncCache(true);
			#else
			if( cacheChanges.length >= CACHE_SAVE_MAX_PENDING ) {
				syncCache(true);
			} else if( !cacheSaveScheduled ) {
				cacheSaveScheduled = true;
				haxe.Timer.delay(() -> syncCache(true), Std.int(CACHE_SAVE_DELAY * 1000));
			}
			#end
		}

		var fullPath = baseDir + e.file;
		var fullOutPath = baseDir + outFile;

		if( !sys.FileSystem.exists(fullPath) ) throw "Missing "+fullPath;

		var fileStat = statTimeAndSize(fullPath);
		var fileSize = fileStat.size;
		var time = hxd.Math.floor(fileStat.time / FILE_TIME_PRECISION);
		var alreadyGen = sys.FileSystem.exists(fullOutPath) && match.ver == conv.version #if disable_res_cache && false #end;

		conv.params = params;
		conv.setSource(fullPath);
		conv.dstPath = fullOutPath;
		conv.baseDir = baseDir;
		conv.originalFilename = e.name;
		var hasLocalParams = conv.hasLocalParams();

		var sameTimeAndSize = match.time == time && match.size == fileSize;
		if( alreadyGen && !hasLocalParams && match.localParamsHash == null && sameTimeAndSize ) {
			conv.cleanup();
			return; // not changed (time stamp)
		}

		var hash = {
			if( sameTimeAndSize )
				match.hash; // not changed (time stamp)
			else
				sha1(conv.srcBytes);
		};
		conv.hash = hash;
		var localContext : Dynamic = null;
		if( match.ver == conv.version && match.hash == hash && match.localContextJson != null ) {
			localContext = try { haxe.Json.parse(match.localContextJson); } catch(e) { null; }
		}
		var localParams = try hasLocalParams ? conv.computeLocalParams(localContext) : null catch( err : haxe.Exception ) {
			conv.cleanup();
			throw err;
		}
		conv.localParams = localParams;
		var localParamsHash = localParams == null ? null : sha1(haxe.io.Bytes.ofString(formatValue(localParams)));
		localContext = conv.getLocalContext();
		var localContextJson = localContext == null ? null : haxe.Json.stringify(localContext);
		if( alreadyGen && match.hash == hash && match.localParamsHash == localParamsHash ) {
			conv.cleanup();
			if( match.time != time || match.size != fileSize || match.localContextJson != localContextJson ) {
				match.time = time;
				match.size = fileSize;
				match.localContextJson = localContextJson;
				saveCache();
			}
			return; // not changed (hash)
		}

		sys.FileSystem.createDirectory(fullOutPath.substr(0, fullOutPath.lastIndexOf("/")));

		onConvert(conv);
		try executeConvert(conv) catch( err : haxe.Exception ) {
			conv.cleanup();
			#if hl
			hl.Api.rethrow(err);
			#else
			throw err;
			#end
		}
		conv.cleanup();

		if( !sys.FileSystem.exists(fullOutPath) )
			throw "Converted output file "+fullOutPath+" was not created";

		match.ver = conv.version;
		match.time = time;
		match.size = fileSize;
		match.hash = hash;
		match.localParamsHash = localParamsHash;
		match.localContextJson = localContextJson;

		saveCache();
	}

	dynamic function executeConvert( conv : Convert ) {
		var prev = hxd.System.allowTimeout;
		hxd.System.allowTimeout = false;
		try conv.convert() catch( err : haxe.Exception ) {
			hxd.System.allowTimeout = prev;
			throw err;
		}
		if( prev ) hxd.System.timeoutTick();
		hxd.System.allowTimeout = prev;
	}

	public function flushCache() {
		if( cacheChanges.length > 0 )
			syncCache(true);
	}

	function syncCache( saveToFile : Bool ) {
		if( saveToFile )
			cacheSaveScheduled = false;
		var cacheFile = baseDir + tmpDir + "cache.dat";
		var needReplay = false;
		var time = try sys.FileSystem.stat(cacheFile).mtime.getTime() catch( e : Dynamic ) 0;
		if( cache == null || time > cacheTime ) {
			cache = try haxe.Unserializer.run(sys.io.File.getContent(cacheFile)) catch( e : Dynamic ) cache == null ? new Map() : cache;
			cacheTime = time;
			needReplay = true;
		}
		if( needReplay ) {
			for( elt in cacheChanges ) {
				var entry = cache.get(elt.file);
				if( entry == null ) {
					entry = [];
					cache.set(elt.file, entry);
				}
				var outFile = elt.item.out;
				var matchIdx = -1;
				for( i => item in entry ) {
					if( item.out == outFile ) {
						matchIdx = i;
						break;
					}
				}
				if( matchIdx == -1 ) {
					entry.push(elt.item);
				} else {
					entry[matchIdx] = elt.item;
				}
			}
		}
		if( !saveToFile || cacheChanges.length == 0 )
			return;
		sys.FileSystem.createDirectory(baseDir + tmpDir);
		sys.io.File.saveContent(cacheFile, haxe.Serializer.run(cache));
		cacheTime = try sys.FileSystem.stat(cacheFile).mtime.getTime() catch( e : Dynamic ) Date.now().getTime();
		cacheChanges.resize(0);
	}

}

#end
