package hxd.fs;

@:keep @:keepSub
class Convert {
	public var sourceExts(default, null):Array<String>;
	public var destExt(default, null):String;

	/**
		Major version of the Convert.
		When incremented, all files processed by this Convert would be rebuilt. **/
	public var version(default, null):Int;

	public var params:Dynamic;
	public var localParams:Dynamic;

	public var srcPath(get, never):String;
	public var dstPath:String;
	public var baseDir:String;
	public var originalFilename:String;
	public var srcBytes(get, never):haxe.io.Bytes;

	@:noCompletion var _srcPath:String;
	@:noCompletion var _srcBytes:haxe.io.Bytes;

	function get_srcPath() {
		return _srcPath;
	}

	function get_srcBytes() {
		if (_srcBytes == null && _srcPath != null)
			_srcBytes = hxd.File.getBytes(_srcPath);
		return _srcBytes;
	}

	public function setSource(path:String) {
		if (path == _srcPath)
			return;
		_srcPath = path;
		_srcBytes = null;
	}

	/*
		The calculated hash for the input source file content.
	*/
	public var hash : String;

	public function new(sourceExts:String, destExt:String) {
		this.sourceExts = sourceExts == null ? null : sourceExts.split(",");
		this.destExt = destExt;
		this.version = 0;
	}

	public function cleanup() {
		params = null;
		localParams = null;
		setSource(null);
		dstPath = null;
		baseDir = null;
		originalFilename = null;
		hash = null;
	}

	public function convert() {
		throw "Not implemented";
	}

	/**
		A function that should return quickly if the convert might have local params or not.
		Do not have access to: srcBytes, hash.
	**/
	public function hasLocalParams():Bool {
		return false;
	}

	/**
		Context will be cached and passed to computeLocalParams next time if file hash has not changed.
		This function will be called after each call to computeLocalParams for refresh the cache.
	**/
	public function getLocalContext():Dynamic {
		return null;
	}

	public function computeLocalParams(context:Dynamic):Dynamic {
		return null;
	}

	function hasParam(name:String) {
		var f:Dynamic = Reflect.field(params, name);
		return f != null && f != false;
	}

	function getParam(name:String):Dynamic {
		var f:Dynamic = Reflect.field(params, name);
		if (f == null)
			throw "Missing required parameter '" + name + "' for converting " + srcPath + " to " + dstPath;
		return f;
	}

	function save(bytes:haxe.io.Bytes) {
		var tmp = dstPath + "." + Std.random(0x7FFFFFFF) + ".tmp";
		hxd.File.saveBytes(tmp, bytes);
		try hxd.File.rename(tmp, dstPath) catch( e : Dynamic ) {
			var same = try hxd.File.getBytes(dstPath).compare(bytes) == 0 catch( e2 : Dynamic ) false;
			hxd.File.delete(tmp);
			if( !same ) throw e;
		}
	}

	function command(cmd:String, args:Array<String>) {
		#if (sys || nodejs)
		var code = nativeCommand(cmd, args);
		#if wine
		if (code != 0)
			code = wineCommand(cmd, args);
		#end
		if (code != 0)
			throw "Command '" + cmd + (args.length == 0 ? "" : " " + args.join(" ")) + "' failed with exit code " + code;
		#else
		throw "Don't know how to run command on this platform";
		#end
	}

	function nativeCommand(cmd:String, args:Array<String>) {
		#if (sys || nodejs)
		#if nodejs
		// no console window for each command on Windows (an Electron app)
		var code : Null<Int> = js.node.ChildProcess.spawnSync(cmd, args, cast { stdio : "inherit", windowsHide : true }).status;
		if (code == null) code = -1;
		#else
		var code = Sys.command(cmd, args);
		#end
		return code;
		#end
		return -1;
	}

	#if wine
	function wineCommand(cmd:String, args:Array<String>) {
		for (i in 0...args.length) {
			// Prefix path strings with wine mount point. Avoid possible confusion with windows-style options by checking split length
			if (StringTools.startsWith(args[i], "/") && args[i].split("/").length > 2)
				args[i] = 'Z:${args[i]}';
		}
		var pathEnv = Sys.getEnv("PATH");

		for (p in pathEnv.split(":")) {
			var path = '$p/$cmd';
			if (!StringTools.endsWith(cmd, ".exe"))
				path += ".exe";
			if (sys.FileSystem.exists(path)) {
				cmd = path;
				break;
			}
		}
		args.unshift(cmd);
		cmd = "wine";
		return nativeCommand(cmd, args);
	}
	#end

	@:persistent static var converts = new Map<String, Array<Convert>>();

	public static function register(c:Convert):Int {
		var dest = converts.get(c.destExt);
		if (dest == null) {
			dest = [];
			converts.set(c.destExt, dest);
		}
		dest.unshift(c); // latest registered get priority ! (allow override defaults)
		return 0;
	}
}

#if (sys || nodejs)

private typedef MatCollideInfo = { ignoreCollide : Bool, ref : Null<String>, name : Null<String> };

class ConvertFBX2HMD extends Convert {

	// computeLocalParams -> convert
	var fbx : hxd.fmt.fbx.Data.FbxNode;
	// context
	var matNames : Array<String>;

	public function new() {
		super("fbx", "hmd");
	}

	override function cleanup() {
		super.cleanup();
		fbx = null;
		matNames = null;
	}

	override function hasLocalParams():Bool {
		if( params != null && params.collide != null )
			return true;
		var dirPath = srcPath.substring(0, srcPath.lastIndexOf("/"));
		var modelPropsPath = dirPath + "/" + h3d.prim.ModelDatabase.FILE_NAME;
		return hxd.File.exists(modelPropsPath);
	}

	override function getLocalContext():Dynamic {
		return matNames == null ? null : { matNames : matNames };
	}

	function parseModelProps( modelPropsPath : String, filePath : String ) : Map<String, hxd.fmt.fbx.HMDOut.ModelParams> {
		var modelParams : Map<String, hxd.fmt.fbx.HMDOut.ModelParams> = null;
		var modelProps : Dynamic = getCachedFile(modelPropsPath, bytes -> haxe.Json.parse(bytes.toString()));
		if( modelProps != null ) {
			for( mp in Reflect.fields(modelProps) ) {
				var mpFile = mp.substring(0, mp.lastIndexOf("/"));
				if( mpFile == filePath ) {
					var mpProps = Reflect.field(modelProps, mp);
					var params : hxd.fmt.fbx.HMDOut.ModelParams = null;
					if( Reflect.hasField(mpProps, h3d.prim.ModelDatabase.COLLIDE_CONFIG) ) {
						var collide = mpProps.collide;
						if( collide == null || Std.isOfType(collide, Array) )
							params = { collide : collide };
					}
					var lods = Reflect.field(mpProps, h3d.prim.ModelDatabase.GENERATED_LODS);
					if( lods != null ) {
						if( params == null ) params = {};
						params.lods = lods;
					}
					if( params != null ) {
						var mpModel = mp.substring(mp.lastIndexOf("/") + 1);
						if( modelParams == null ) modelParams = [];
						modelParams.set(mpModel, params);
					}
				}
			}
		}
		return modelParams;
	}

	function findIgnoredMaterials( matPropsPath : String, filePath : String, matNames : Array<String> ) {
		var ignoredMaterials : Array<String> = [];
		var matProps = getCachedFile(matPropsPath, loadMatProps);
		if( matProps != null ) {
			for( configProps in matProps ) {
				for( matName in matNames ) {
					var m = configProps.get(matName + "/" + filePath);
					if( m == null )
						m = configProps.get(matName);
					if( m == null )
						continue;
					if( m.ignoreCollide ) {
						ignoredMaterials.push(matName);
						continue;
					}
					// Look up the material library
					if( m.ref != null && m.name != null ) {
						var lib = getCachedFile(baseDir + m.ref, loadMatLib);
						if( lib != null && lib.get(m.name) == true )
							ignoredMaterials.push(matName);
					}
				}
			}
		}
		return ignoredMaterials;
	}

	override function computeLocalParams(context:Dynamic):Dynamic {
		var filePath = srcPath.substring(srcPath.lastIndexOf("/") + 1);
		var dirPath = srcPath.substring(0, srcPath.lastIndexOf("/"));
		// Parse model.props to find modelParams
		var modelPropsPath = dirPath + "/" + h3d.prim.ModelDatabase.FILE_NAME;
		var modelParams = parseModelProps(modelPropsPath, filePath);
		var hasCollide = params != null && params.collide != null;
		if( modelParams != null ) {
			for( p in modelParams )
				if( Reflect.hasField(p, h3d.prim.ModelDatabase.COLLIDE_CONFIG) )
					hasCollide = true;
		}
		// Parse fbx and material.props to find ignoredMaterials if has any collide config
		var ignoredMaterials : Array<String> = [];
		if( hasCollide ) {
			// Parse fbx to find used materials or get from context
			if( context != null && context.matNames != null && Std.isOfType(context.matNames, Array) ) {
				matNames = context.matNames;
			}
			if( matNames == null ) {
				fbx = try hxd.fmt.fbx.Parser.parse(srcBytes) catch (e:Dynamic) throw Std.string(e) + " in " + srcPath;
				var matNodes = hxd.fmt.fbx.Data.FbxTools.getAll(fbx, "Objects.Material");
				matNames = [];
				for( o in matNodes ) {
					var name = hxd.fmt.fbx.Data.FbxTools.getName(o);
					matNames.push(name);
				}
			}
			// Parse material.props to find material config
			var matPropsPath = dirPath + "/materials.props";
			ignoredMaterials = findIgnoredMaterials(matPropsPath, filePath, matNames);
		}
		var localParams = {};
		if( ignoredMaterials.length > 0 )
			Reflect.setField(localParams, "ignoreCollideMaterials", ignoredMaterials);
		if( modelParams != null )
			Reflect.setField(localParams, "modelParams", modelParams);
		if( Reflect.fields(localParams).length == 0 )
			localParams = null;
		return localParams;
	}

	override function convert() {
		if( fbx == null ) {
			fbx = try hxd.fmt.fbx.Parser.parse(srcBytes) catch (e:Dynamic) throw Std.string(e) + " in " + srcPath;
		}
		var hmdout = new hxd.fmt.fbx.HMDOut(srcPath);
		configureHMDOut(hmdout);
		hmdout.load(fbx);
		var isAnim = h3d.anim.Animation.isAnimation(originalFilename);
		var hmd = hmdout.toHMD(null, !isAnim);
		var out = new haxe.io.BytesOutput();
		new hxd.fmt.hmd.Writer(out).write(hmd);
		save(out.getBytes());
	}

	public function configureHMDOut( hmdout : hxd.fmt.fbx.HMDOut ) {
		if (params != null) {
			if (params.normals)
				hmdout.generateNormals = true;
			if (params.precise) {
				hmdout.highPrecision = true;
				hmdout.fourBonesByVertex = true;
			}
			if (params.maxBones != null)
				hmdout.maxBonesPerSkin = params.maxBones;
			if (params.tangents != null)
				hmdout.generateTangents = true;
			if (params.collide != null) {
				var collide = params.collide;
				hmdout.generateCollides = {
					maxConvexHulls : collide.maxConvexHulls,
					unit : collide.unit,
					scale : collide.scale,
				};
			}
			if (params.lowp != null) {
				var m:haxe.DynamicAccess<String> = params.lowp;
				hmdout.lowPrecConfig = [];
				for (k in m.keys()) {
					var prec : hxd.BufferFormat.Precision = switch (m.get(k)) {
						case "f16": F16;
						case "u8": U8;
						case "s8": S8;
						case "remove":
							switch(k) {
							case "color": hmdout.noColor = true;
							default: throw "Removal of attribute " + k + " is not supported";
							}
							hxd.BufferFormat.Precision.fromInt(-1);
						case x: throw "Invalid precision '" + x + "' should be u8|s8|f16";
					}
					if (prec.toInt() != -1)
						hmdout.lowPrecConfig.set(k, prec);
				}
			}
			if ( params.optimizeMesh != null )
				hmdout.optimizeMesh = params.optimizeMesh;
			if (params.lodsDecimation != null) {
				var config: Array<Float> = params.lodsDecimation;
				hmdout.lodsDecimation = [for(lod in config) lod];
			}
			if (params.lodsLegacy)
				hmdout.lodsLegacy = true;
			if (params.collisionThresholdHeight != null)
				hmdout.collisionThresholdHeight = params.collisionThresholdHeight;
			if (params.collisionUseLowLod != null)
				hmdout.collisionUseLowLod = params.collisionUseLowLod;
			if (params.noCollision != null)
				hmdout.noCollision = params.noCollision;
			if (params.legacyScaleAxisConversion != null)
				hmdout.legacyScaleAxisConversion = params.legacyScaleAxisConversion;
			if (params.legacySkinImport != null)
				hmdout.legacySkinImport = params.legacySkinImport;
			if (params.maxUVs != null)
				hmdout.maxUVs = params.maxUVs;
		}
		if( localParams != null ) {
			if( localParams.ignoreCollideMaterials != null ) {
				hmdout.ignoreCollides = localParams.ignoreCollideMaterials;
			}
			if( localParams.modelParams != null ) {
				hmdout.modelParams = localParams.modelParams;
			}
		}
	}

	static var fileCache = new Map<String, { time : Float, size : Int, value : Dynamic }>();

	static function getCachedFile<T>( path : String, build : haxe.io.Bytes -> T ) : Null<T> {
		if( !hxd.File.exists(path) )
			return null;
		var stat = @:privateAccess hxd.fs.FileConverter.statTimeAndSize(path);
		var cached = fileCache.get(path);
		if( cached != null && cached.time == stat.time && cached.size == stat.size )
			return cached.value;
		var value = build(hxd.File.getBytes(path));
		fileCache.set(path, { time : stat.time, size : stat.size, value : value });
		return value;
	}

	static function loadMatProps( bytes : haxe.io.Bytes ) : Array<Map<String, MatCollideInfo>> {
		var configs = [];
		var materials = haxe.Json.parse(bytes.toString()).materials;
		for( config in Reflect.fields(materials) ) {
			var configProps = Reflect.field(materials, config);
			var mats = new Map<String, MatCollideInfo>();
			for( key in Reflect.fields(configProps) ) {
				var m : Dynamic = Reflect.field(configProps, key);
				if( m == null ) continue;
				var ignoreCollide = m.ignoreCollide == true;
				if( !ignoreCollide && (m.__ref == null || m.name == null) ) continue;
				mats.set(key, { ignoreCollide : ignoreCollide, ref : m.__ref, name : m.name });
			}
			configs.push(mats);
		}
		return configs;
	}

	static function loadMatLib( bytes : haxe.io.Bytes ) : Map<String, Bool> {
		var mats = new Map<String, Bool>();
		var children : Array<Dynamic> = haxe.Json.parse(bytes.toString())?.children ?? [];
		for( c in children ) {
			if( c.type != "material" || c.name == null ) continue;
			if( !mats.exists(c.name) )
				mats.set(c.name, c.props?.PBR?.ignoreCollide == true);
		}
		return mats;
	}

	static var _ = Convert.register(new ConvertFBX2HMD());
}

class Command extends Convert {
	var cmd:String;
	var args:Array<String>;

	public function new(fr, to, cmd:String, args:Array<String>) {
		super(fr, to);
		this.cmd = cmd;
		this.args = args;
	}

	override function convert() {
		command(cmd, [for (a in args) if (a == "%SRC") srcPath else if (a == "%DST") dstPath else a]);
	}
}

class ConvertWAV2MP3 extends Convert {
	public function new() {
		super("wav", "mp3");
	}

	override function convert() {
		var args = ["--silent"];
		var sampleRate = 44100;
		if(hasParam("samplerate")) {
			sampleRate = getParam("samplerate");
		}
		if(hasParam("mono")) {
			var f = sys.io.File.read(srcPath);
			var wav = new format.wav.Reader(f).read();
			f.close();
			if (wav.header.channels >= 2) {
				args = args.concat(["-m", "m", "-a"]);
			}
		}
		if(hasParam("bitrate")) {
			args = args.concat(["-b", Std.string(getParam("bitrate"))]);
		} else {
			args.push("-h");
		}
		args = args.concat(["--resample", Std.string(sampleRate)]);
		args = args.concat([srcPath, dstPath]);
		command("lame", args);
	}

	static var _ = Convert.register(new ConvertWAV2MP3());
}

class ConvertWAV2OGG extends Convert {
	public function new() {
		super("wav", "ogg");
	}

	override function convert() {
		var cmd = "oggenc";
		if (Sys.systemName() == "Windows")
			cmd = "oggenc2";
		var args = ["--quiet"];
		var sampleRate = 44100;
		if(hasParam("samplerate")) {
			sampleRate = getParam("samplerate");
		}
		if (hasParam("mono")) {
			var f = sys.io.File.read(srcPath);
			var wav = new format.wav.Reader(f).read();
			f.close();
			if (wav.header.channels >= 2) {
				args.push("--downmix");
			}
		}
		if(hasParam("bitrate")) {
			args = args.concat(["-b", Std.string(getParam("bitrate"))]);
		}
		args = args.concat(["--resample", Std.string(sampleRate)]);
		args = args.concat([srcPath, "-o", dstPath]);
		command(cmd, args);
	}

	static var _ = Convert.register(new ConvertWAV2OGG());
}

class ConvertTGA2PNG extends Convert {
	public function new() {
		super("tga", "png");
	}

	override function convert() {
		var input = new haxe.io.BytesInput(sys.io.File.getBytes(srcPath));
		var r = new format.tga.Reader(input).read();
		if (r.header.imageType != UncompressedTrueColor || r.header.bitsPerPixel != 32)
			throw "Not supported " + r.header.imageType + "/" + r.header.bitsPerPixel;
		var w = r.header.width;
		var h = r.header.height;
		var pix = hxd.Pixels.alloc(w, h, ARGB);
		var access:hxd.Pixels.PixelsARGB = pix;
		var p = 0;
		for (y in 0...h)
			for (x in 0...w) {
				var c = r.imageData[x + y * w];
				access.setPixel(x, y, c);
			}
		switch (r.header.imageOrigin) {
			case BottomLeft:
				pix.flipY();
			case TopLeft:
			default:
				throw "Not supported " + r.header.imageOrigin;
		}
		sys.io.File.saveBytes(dstPath, pix.toPNG());
	}

	static var _ = Convert.register(new ConvertTGA2PNG());
}

class ConvertFNT2BFNT extends Convert {
	var emptyTile:h2d.Tile;

	public function new() {
		// Fake tile create subs before discarding the font.
		emptyTile = @:privateAccess new h2d.Tile(null, 0, 0, 0, 0, 0, 0);
		super("fnt", "bfnt");
		version = 1;
	}

	override public function convert() {
		var font = hxd.fmt.bfnt.FontParser.parse(srcBytes, srcPath, resolveTile);
		var out = new haxe.io.BytesOutput();
		new hxd.fmt.bfnt.Writer(out).write(font);
		save(out.getBytes());
	}

	function resolveTile(path:String):h2d.Tile {
		if (!sys.FileSystem.exists(path))
			throw "Could not resolve BitmapFont texture reference at path: " + path;
		return emptyTile;
	}

	static var _ = Convert.register(new ConvertFNT2BFNT());
}

class CompressIMG extends Convert {
	static var TEXCONV_FMT = [
		"R16F" => "R16_FLOAT",
		"R32F" => "R32_FLOAT",
		"RG16F" => "R16G16_FLOAT",
		"RG32F" => "R32G32_FLOAT",
		"RGB16F" => "R16G16B16_FLOAT",
		"RGB32F" => "R32G32B32_FLOAT",
		"RGBA16F" => "R16G16B16A16_FLOAT",
		"RGBA32F" => "R32G32B32A32_FLOAT",
		"R8" => "R8_UNORM",
		"RG8" => "R8G8_UNORM",
		"RGBA" => "R8G8B8A8_UNORM",
		"R16U" => "R16_UNORM",
		"RG16U" => "R16G16_UNORM",
		"RGBA16U" => "R16G16B16A16_UNORM",
		"BC1" => "BC1_UNORM",
		"BC3" => "BC3_UNORM",
		"BC4" => "BC4_UNORM",
		"BC5" => "BC5_UNORM",
		"BC7" => "BC7_UNORM"
	];

	static inline var DDS_MAGIC = 0x20534444;
	static inline var DDS_HEADER_SIZE = 128;
	static inline var DDS_PITCH_POS = 20;
	static inline var DDS_FOURCC_POS = 84;
	static inline var D3DFMT_A16B16G16R16F = 113;
	static inline var D3DFMT_A32B32G32R32F = 116;

	static function isDDSFloat32(b:haxe.io.Bytes) {
		return b.length > DDS_HEADER_SIZE && b.getInt32(0) == DDS_MAGIC && b.getInt32(DDS_FOURCC_POS) == D3DFMT_A32B32G32R32F;
	}

	static function ddsFloat32to16(src:haxe.io.Bytes) {
		var count = (src.length - DDS_HEADER_SIZE) >> 2;
		var out = haxe.io.Bytes.alloc(DDS_HEADER_SIZE + count * 2);
		out.blit(0, src, 0, DDS_HEADER_SIZE);
		out.setInt32(DDS_PITCH_POS, src.getInt32(DDS_PITCH_POS) >> 1);
		out.setInt32(DDS_FOURCC_POS, D3DFMT_A16B16G16R16F);
		for (i in 0...count)
			out.setUInt16(DDS_HEADER_SIZE + i * 2, hxd.BufferFormat.float32to16(src.getFloat(DDS_HEADER_SIZE + i * 4)));
		return out;
	}

	function makeImage(path:String) {
		return @:privateAccess new hxd.res.Image(new hxd.fs.BytesFileSystem.BytesFileEntry(path, sys.io.File.getBytes(path)));
	}

	function runTexconv(srcPath:String, dstPath:String, args:Array<String>, outExt = "DDS") {
		var tmpPath = new haxe.io.Path(dstPath);
		tmpPath.ext = "tmp." + new haxe.io.Path(srcPath).ext;
		var input = tmpPath.toString();
		try sys.FileSystem.deleteFile(input) catch (e) {};
		sys.io.File.copy(srcPath, input);
		try sys.FileSystem.deleteFile(dstPath) catch (e) {};
		command("texconv", ["-y", "-nologo"].concat(args).concat([input]));
		tmpPath.ext = 'tmp.$outExt';
		var output = tmpPath.toString();
		if ( sys.FileSystem.exists(output) )
			sys.FileSystem.rename(output, dstPath);
		try sys.FileSystem.deleteFile(input) catch (e) {};
		return dstPath;
	}

	override function convert() {
		var cleanupFiles : Array<String> = null;
		function cleanup() {
			if(cleanupFiles == null) return;
			for(file in cleanupFiles) {
				try sys.FileSystem.deleteFile(file) catch (e:Dynamic) {};
			}
		}
		function tempFile(path: String, tag: String, ext=null) : String {
			var spath = new haxe.io.Path(path);
			var tmp = Sys.getEnv("TEMP") + '/${spath.file}.$tag.' + (ext != null ? ext : spath.ext);
			tmp = haxe.io.Path.normalize(tmp);
			if(cleanupFiles == null) cleanupFiles = [];
			cleanupFiles.push(tmp);
			return tmp;
		}

		var cachedImage : hxd.res.Image = null;
		inline function getSrc() {
			if (cachedImage == null)
				cachedImage = makeImage(srcPath);
			return cachedImage;
		}
		inline function isSrc16Bits() {
			return getSrc().getPixelFormat().match(R16F|R16U|RG16F|RG16U|RGB16F|RGB16U|RGBA16F|RGBA16U);
		}
		inline function isSrc4x4aligned() {
			var info = getSrc().getInfo();
			return (info.width & 3) == 0 && (info.height & 3) == 0;
		}

		if (srcBytes.length == 0) {
			save(srcBytes);
			return;
		}
		var dstFmt : String = getParam("format");
		// texconv would regenerate the mips, which hold the prefiltered levels of env maps
		if (dstFmt == "RGBA16F" && isDDSFloat32(srcBytes)) {
			save(ddsFloat32to16(srcBytes));
			return;
		}
		var mips = hasParam("mips") && getParam("mips") == true;
		if (hasParam("size")) {
			var maxSize = getParam("size");
			var image = getSrc();
			var pxls = image.getPixels();
			var srcFmt = Std.string(image.getPixelFormat());
			var fmt = TEXCONV_FMT.get(srcFmt) ?? "RGBA";
			if (pxls.width == pxls.height && pxls.width > maxSize) {
				var resized = tempFile(srcPath, "resized", "dds");
				var ssize = "" + maxSize;
				var args = ["-m", "0", "-sepalpha", "-w", ssize, "-h", ssize, "-f", fmt];
				if (hasParam("filter"))
					args = args.concat(["-if", getParam("filter")]);
				runTexconv(srcPath, resized, args);
				setSource(resized);
				cachedImage = null;
			}
		}
		var isBCFormat = dstFmt.indexOf("BC") == 0;
		var fix4x4 = isBCFormat && !isSrc4x4aligned();
		var alphaCoverage : Null<Float> = mips && hasParam("alphaCoverage") ? getParam("alphaCoverage") : null;
		var useTc = !isBCFormat || fix4x4 || isSrc16Bits() || alphaCoverage != null;
		var tcFmt = useTc ? TEXCONV_FMT.get(dstFmt) : null;
		if (tcFmt != null) {
			var args = ["-f", tcFmt, "-srgb"];
			if (!mips)
				args = ["-m", "1"].concat(args);
			if (alphaCoverage != null)
				args = ["-keepcoverage", "" + alphaCoverage].concat(args);
			if (hasParam("alpha") && dstFmt == "BC1")
				args = ["-at", ""+ Std.parseInt("" + getParam("alpha")) / 256.0].concat(args);
			if (fix4x4) {
				var info = getSrc().getInfo();
				args = args.concat(["-w", "" + ((info.width + 3) & ~3), "-h", "" + ((info.height + 3) & ~3)]);
			}
			runTexconv(srcPath, dstPath, args);
			return cleanup();
		}
		var path = new haxe.io.Path(srcPath);
		if (path.ext == "dds") {
			var image = makeImage(srcPath);
			var info = image.getInfo();
			if (info.layerCount > 1 && info.dataFormat == Dds) {
				var oldPath = srcPath;
				for (layer in 0...info.layerCount) {
					var layerPixels = [];
					for (mip in 0...info.mipLevels) {
						var pixels = image.getPixels(null, layer * info.mipLevels + mip);
						layerPixels.push(pixels);
					}
					var layerBytes = hxd.Pixels.toDDSLayers(layerPixels);
					for (pixels in layerPixels)
						pixels.dispose();
					var tmpPath = dstPath + path.file + "_" + layer + "." + path.ext;
					sys.io.File.saveBytes(tmpPath, layerBytes);
					setSource(tmpPath);
					convert();
					sys.FileSystem.deleteFile(tmpPath);
				}
				setSource(oldPath);
				var convertPixels = [];
				for (layer in 0...info.layerCount) {
					var layerPath = dstPath + path.file + "_" + layer + "_dds_" + dstFmt + "." + path.ext;
					var image = makeImage(layerPath);
					for (mip in 0...info.mipLevels) {
						var pixels = image.getPixels(null, mip);
						convertPixels.push(pixels);
					}
					sys.FileSystem.deleteFile(layerPath);
				}
				var convertBytes = hxd.Pixels.toDDSLayers(convertPixels);
				for (pixels in convertPixels)
					pixels.dispose();
				var tmpPath = dstPath + path.file + "_" + dstFmt + "." + path.ext;
				sys.io.File.saveBytes(tmpPath, convertBytes);
				return cleanup();
			}
		}
		var args = ["-silent"];
		if (mips) {
			args.push("-miplevels");
			args.push("20"); // max ?
		}
		var ext = srcPath.split(".").pop();
		var tmpPath = null;
		if (ext == "envd" || ext == "envs") {
			// copy temporary (compressonator uses file extension ;_;)
			tmpPath = tempFile(dstPath, "tmp", "dds");
			sys.io.File.saveBytes(tmpPath, sys.io.File.getBytes(srcPath));
		}
		if (hasParam("alpha") && dstFmt == "BC1")
			args = args.concat(["-DXT1UseAlpha", "1", "-AlphaThreshold", "" + getParam("alpha")]);
		args = args.concat(["-fd", "" + getParam("format"), tmpPath == null ? srcPath : tmpPath, dstPath]);
		command("CompressonatorCLI", args);
		cleanup();
	}

	static var _ = Convert.register(new CompressIMG("png,tga,jpg,jpeg,dds,envd,envs", "dds"));
}

class DummyConvert extends Convert {
	override function convert() {
		save(haxe.io.Bytes.alloc(0));
	}

	static var _ = [
		Convert.register(new DummyConvert(null, "dummy")),
		Convert.register(new DummyConvert(null, "remove"))
	];
}

class ConvertBinJSON extends Convert {
	override function convert() {
		var json = haxe.Json.parse(srcBytes.toString());
		var out = new haxe.io.BytesOutput();
		new hxd.fmt.hbson.Writer(out).write(json);
		save(out.getBytes());
	}

	static var _ = [Convert.register(new ConvertBinJSON("json,prefab,l3d,fx,shgraph", "hbson"))];
}

class ConvertSVGToMSDF extends Convert {
	override function convert() {
		var size = hasParam("size") ? getParam("size") : 128;
		command("msdfgen.exe", ["-svg", srcPath, "-size", '$size', '$size', "-autoframe", "-o", dstPath]);
	}

	static var _ = Convert.register(new ConvertSVGToMSDF("svg", "png"));
}
#end
