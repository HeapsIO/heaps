package h3d.mat;
import h3d.mat.Data;

@:allow(h3d)
#if !macro
@:build(hxd.impl.BitsBuilder.build())
#end
class Texture {

	static var UID = 0;
	static final PREVENT_AUTO_DISPOSE = 0x7FFFFFFF;

	/**
		The default texture color format
	**/
	public static var nativeFormat(default,never) : TextureFormat =
		#if (usesys && !hlvk && !hldx && !hlsdl && !usegl && !macro)
			haxe.GraphicsDriver.nativeFormat
		#else
			RGBA
		#end;
	public static var TRILINEAR_FILTERING_ENABLED : Bool = true;
	public static var DEFAULT_WRAP : Wrap = Clamp;

	var t : h3d.impl.Driver.Texture;
	var mem : h3d.impl.MemoryManager;
	var allocPos : hxd.impl.AllocPos;
	public var id(default, null) : Int;
	public var name(default, null) : String;
	public var width(default, null) : Int;
	public var height(default, null) : Int;
	public var flags(default, null) : haxe.EnumFlags<TextureFlags>;
	public var format(default, null) : TextureFormat;

	var lastFrame(default,set) : Int;
	var bits : Int;
	var waitLoads : Array<Void -> Void>;
	@:bits(bits) public var mipMap : MipMap;
	@:bits(bits) public var filter : Filter;
	@:bits(bits) public var wrap : Wrap;
	@:bits(bits, 11) public var slice : Int;
	public var layerCount(get, never) : Int;
	@:bits(bits, 4) var __startingMip : Int;
	@:bits(bits, 7) var packedLodBias : Int;
	@:bits(bits, 4) var packedAnisotropicMaxLevel : Int = 15;
	public var lodBias(get, set) : Float;
	public var mipLevels(get, never) : Int;
	public var anisotropicMaxLevel(get, set) : Int;
	public var startingMip(get,set) : Int;
	/**
		The most detailed mip level allocated on the GPU : mip levels before it are not allocated,
		and the texture is sampled starting at this level.
	**/
	public var residentMip(default,null) : Int = 0;
	/**
		For a Streamed texture, the last frame (hxd.Timer.frameCount) in which the texture was visible, see `markVisible`.
	**/
	public var visibleFrame(default,null) : Int = -1;
	var customMipLevels : Int;
	/**
		A 1x1 texture is allocated while the texture is loading (see hxd.res.Image)
	**/
	var isPlaceholder : Bool;

	/**
		If this callback is set, the texture can be re-allocated when the 3D context has been lost or when
		it's been free because of lack of memory.
	**/
	public var realloc : Void -> Void;

	/**
		When the texture is used as render target, tells which depth buffer will be used.
		If set to null, depth testing is disabled.
	**/
	public var depthBuffer : Texture;

	var tmpColor : h3d.Vector4;

	function set_lastFrame(lf:Int) {
		if( lastFrame != PREVENT_AUTO_DISPOSE ) lastFrame = lf;
		return lastFrame;
	}

	inline function get_startingMip() {
		return __startingMip;
	}

	inline function set_startingMip(v:Int) {
		return __startingMip = v;
	}

	function get_mipLevels() {
		if( !flags.has(MipMapped) )
			return 1;
		if( customMipLevels > 0 )
			return customMipLevels;
		/* atm we don't allow textures with mipmaps < max levels */
		var lv = 1;
		var w = width, h = height;
		while( (w >> lv) >= 1 || (h >> lv) >= 1 ) lv++;
		return lv;
	}

	function get_lodBias() : Float {
		final fBits = 1 << (7 - 5);
		var iPart = (packedLodBias >> 2) - 15;
		var fPart = packedLodBias & (fBits - 1);
		var v : Float = iPart + (fPart / fBits);
		return v;
	}

	function set_lodBias(v:Float) {
		v = hxd.Math.clamp(v, -15.0, 16.0) + 15.0;
		var iPart = hxd.Math.floor(v);
		var fPart = hxd.Math.ufmod(v, 1.0);
		final fBits = 1 << (7 - 5);
		packedLodBias = iPart << 2 | hxd.Math.floor(fPart * (fBits - 1));
		return v;
	}

	function get_anisotropicMaxLevel() : Int {
		return packedAnisotropicMaxLevel + 1;
	}

	function set_anisotropicMaxLevel(v:Int) {
		packedAnisotropicMaxLevel = hxd.Math.iclamp(v - 1, 0, 15);
		return v;
	}

	public function new(w, h, ?flags : Array<TextureFlags>, ?format : TextureFormat ) {
		if( format == null ) format = nativeFormat;
		this.id = ++UID;
		this.format = format;
		this.flags = new haxe.EnumFlags();
		if( flags != null )
			for( f in flags )
				this.flags.set(f);

		#if !noEngine
		var engine = h3d.Engine.getCurrent();
		this.mem = engine.mem;
		#end

		var tw = 1, th = 1;
		while( tw < w ) tw <<= 1;
		while( th < h) th <<= 1;
		if( tw != w || th != h )
			this.flags.set(IsNPOT);

		this.width = w;
		this.height = h;
		if ( this.flags.has(MipMapped) )
			this.mipMap = TRILINEAR_FILTERING_ENABLED ? Linear : Nearest;
		else
			this.mipMap = None;
		this.filter = Linear;
		this.wrap = DEFAULT_WRAP;
		this.lodBias = 0.0;
		this.allocPos = hxd.impl.AllocPos.make();
		this.slice = 0;
		if( !this.flags.has(NoAlloc) && width > 0 ) alloc();
	}

	function get_layerCount() {
		return flags.has(Cube) ? 6 : 1;
	}

	public function alloc() {
		if ( t == null )
			mem.allocTexture(this);
	}

	public function isSRGB() {
		return format.match(SRGB | SRGB_ALPHA);
	}

	function checkAlloc() {
		if( t == null && realloc != null ) {
			alloc();
			realloc();
		}
	}

	public function clone() {
		checkAlloc();
		if( t == null ) throw "Can't clone disposed texture";
		var old = lastFrame;
		preventAutoDispose();
		var flags = [];
		for( f in [Target,Cube,MipMapped,IsArray] )
			if( this.flags.has(f) )
				flags.push(f);
		var t = new Texture(width, height, flags, format);
		t.name = this.name;
		#if !macro
		if(this.flags.has(Cube))
			h3d.pass.CubeCopy.run(this, t);
		else
		#end
			h3d.pass.Copy.run(this, t);
		@:bypassAccessor lastFrame = old;
		return t;
	}

	/**
		In case we run out of GPU memory, textures that hasn't been used for a long time will be disposed.
		Calling this will make this texture not considered for auto disposal.
	**/
	public function preventAutoDispose() {
		lastFrame = PREVENT_AUTO_DISPOSE;
	}

	/**
		Records that the texture is used by something visible during the current frame.
		Streamed textures that are not visible lose mip levels when the streaming budget is exceeded (see hxd.res.TextureStream).
	**/
	public inline function markVisible() {
		visibleFrame = hxd.Timer.frameCount;
	}

	/**
		Some textures might take some time to load. You can check flags.has(Loading)
		or add a waitLoad callback which will get called either immediately if the texture is already loaded
		or when loading is complete.
	**/
	public function waitLoad( f : Void -> Void ) {
		if( !flags.has(Loading) ) {
			f();
			return;
		}
		if( waitLoads == null ) waitLoads = [];
		waitLoads.push(f);
	}

	function toString() {
		var str = name;
		if( name == null ) {
			str = "Texture_" + id;
			if( allocPos != null ) str += "(" + allocPos.position + ")";
		}
		if ( flags.has(Is3D) )
			str += "("+width+"x"+height+"x"+layerCount+")";
		else
			str += "("+width+"x"+height+")";
		return str;
	}

	public function setName(n) {
		name = n;
	}

	public inline function isDisposed() {
		// realloc unsupported on depth buffers.
		return t == null && (isDepth() || realloc == null);
	}

	public function resize(width, height) {
		dispose();
		residentMip = 0;

		var tw = 1, th = 1;
		while( tw < width ) tw <<= 1;
		while( th < height ) th <<= 1;
		if( tw != width || th != height )
			this.flags.set(IsNPOT);
		else
			this.flags.unset(IsNPOT);

		this.width = width;
		this.height = height;

		if( !flags.has(NoAlloc) )
			alloc();
	}

	public function clearF( r : Float = 0., g : Float = 0., b : Float = 0., a : Float = 0., layer = -1 ) {
		alloc();
		if( !flags.has(Target) ) throw "Texture should be target";
		var engine = h3d.Engine.getCurrent();
		if( tmpColor == null )
			tmpColor = new h3d.Vector4();
		tmpColor.set(r, g, b, a);
		if( layer < 0 ) {
			for( i in 0...layerCount ) {
				for ( j in 0...mipLevels ) {
					engine.pushTarget(this, i, j);
					engine.clearF(tmpColor);
					engine.popTarget();
				}
			}
		} else {
			for ( i in 0...mipLevels ) {
				engine.pushTarget(this, layer, i);
				engine.clearF(tmpColor);
				engine.popTarget();
			}
		}
	}

	public function clear( color : Int, alpha = 1., layer = -1 ) {
		alloc();
		if( width == 0 || height == 0 ) return;
		if( #if ((usegl || hlsdl || js) && !dx12) true #else flags.has(Target) #end && (width != 1 || height != 1) ) {
			var engine = h3d.Engine.getCurrent();
			color |= Std.int(hxd.Math.clamp(alpha)*255) << 24;
			if( layer < 0 ) {
				for( i in 0...layerCount ) {
					for ( j in 0...mipLevels ) {
						engine.pushTarget(this, i, j);
						engine.clear(color);
						engine.popTarget();
					}
				}
			} else {
				for ( i in 0...mipLevels ) {
					engine.pushTarget(this, layer, i);
					engine.clear(color);
					engine.popTarget();
				}
			}
		} else if( format.match(RGBA32F | R32F | R16U) ) {
			var p = hxd.Pixels.alloc(width, height, format);
			var c = h3d.Vector4.fromColor(color);
			c.w = hxd.Math.clamp(alpha);
			for( y in 0...height )
				for( x in 0...width )
					p.setPixelF(x, y, c);
			uploadClearPixels(p, layer);
		} else {
			var p = hxd.Pixels.alloc(width, height, nativeFormat);
			var k = 0;
			var b = color & 0xFF, g = (color >> 8) & 0xFF, r = (color >> 16) & 0xFF, a = Std.int(alpha * 255);
			if( a < 0 ) a = 0 else if( a > 255 ) a = 255;
			switch( nativeFormat ) {
			case RGBA:
			case BGRA:
				// flip b/r
				var tmp = r;
				r = b;
				b = tmp;
			default:
				throw "TODO";
			}
			for( i in 0...width * height ) {
				p.bytes.set(k++,r);
				p.bytes.set(k++,g);
				p.bytes.set(k++,b);
				p.bytes.set(k++,a);
			}
			uploadClearPixels(p, layer);
		}
	}

	function uploadClearPixels( p : hxd.Pixels, layer : Int ) {
		if( layer < 0 ) {
			for( i in 0...layerCount )
				uploadPixels(p, 0, i);
		} else
			uploadPixels(p, 0, layer);
		p.dispose();
	}

	public function setResidentMip( mip : Int ) {
		if( mip == residentMip )
			return true;
		if( mip < 0 || mip >= mipLevels )
			throw "Invalid resident mip " + mip + " (" + mipLevels + " mip levels)";
		if( flags.has(Target) || flags.has(Writable) || flags.has(Is3D) || isDepth() )
			throw "Resident mip is not supported for " + this;
		if( format.match(S3TC(_)) && mip > 0 && ((width >> mip) & 3 != 0 || (height >> mip) & 3 != 0) )
			throw "Resident mip " + mip + " of compressed texture " + this + " should be a 4x4 multiple";
		if( !mem.driver.hasFeature(h3d.impl.Driver.Feature.ResidentMips) )
			return false;
		if( t == null ) {
			residentMip = mip;
			return true;
		}
		return mem.setResidentMip(this, mip);
	}

	function checkSize(width, height, mip) {
		if( mip < residentMip )
			throw "Mip level " + mip + " is not resident (residentMip = " + residentMip + ")";
		var mw = this.width >> mip; if( mw == 0 ) mw = 1;
		var mh = this.height >> mip; if( mh == 0 ) mh = 1;
		if( width != mw || height != mh )
			throw "Invalid upload size : " + width + "x" + height + " should be " + mw + "x" + mh;
	}

	function checkMipMapGen(mipLevel,layer) {
		if( mipLevel == 0 && flags.has(MipMapped) && !flags.has(ManualMipMapGen) && layer == layerCount - 1 )
			mem.driver.generateMipMaps(this);
	}

	public function uploadBitmap( bmp : hxd.BitmapData, mipLevel = 0, layer = 0 ) {
		alloc();
		checkSize(bmp.width, bmp.height, mipLevel);
		mem.driver.uploadTextureBitmap(this, bmp, mipLevel, layer);
		flags.set(WasCleared);
		checkMipMapGen(mipLevel, layer);
	}

	public function uploadPixels( pixels : hxd.Pixels, mipLevel = 0, layer = 0 ) {
		alloc();
		checkSize(pixels.width, pixels.height, mipLevel);
		mem.driver.uploadTexturePixels(this, pixels, mipLevel, layer);
		flags.set(WasCleared);
		checkMipMapGen(mipLevel, layer);
	}

	public function dispose() {
		if( t != null )
			mem.deleteTexture(this);
	}

	public function hasStencil() {
		return switch( format ) {
		case Depth24Stencil8, Depth32Stencil8: true;
		default: false;
		}
	}

	public function isDepth() {
		return switch( format ) {
		case Depth16, Depth24, Depth24Stencil8, Depth32, Depth32Stencil8: true;
		default: false;
		}
	}

	public function getHandle() : h3d.mat.TextureHandle {
		return mem.driver.getTextureHandle(this);
	}

	/**
		This will return the default depth buffer, which is automatically resized to the screen size.
	**/
	public static function getDefaultDepth() {
		return h3d.Engine.getCurrent().driver.getDefaultDepthBuffer();
	}

	/**
		Downloads the current texture data from the GPU.
		Beware, this is a very slow operation that shouldn't be done during rendering.
	**/
	public function capturePixels( face = 0, mipLevel = 0, ?region:h2d.col.IBounds ) : hxd.Pixels {
		checkAlloc();
		var old = lastFrame;
		preventAutoDispose();
		var pix = mem.driver.capturePixels(this, face, mipLevel, region);
		@:bypassAccessor lastFrame = old;
		return pix;
	}

	public static function fromBitmap( bmp : hxd.BitmapData ) {
		var t = new Texture(bmp.width, bmp.height);
		t.uploadBitmap(bmp);
		return t;
	}

	public static function fromPixels( pixels : hxd.Pixels, ?format ) {
		var t = new Texture(pixels.width, pixels.height, null, format != null ? format : pixels.format);
		t.uploadPixels(pixels);
		return t;
	}

	/**
		Creates a 1x1 texture using the RGB color passed as parameter.
	**/
	public static function fromColor( color : Int, alpha = 1. ) {
		var engine = h3d.Engine.getCurrent();
		var aval = Std.int(alpha * 255);
		if( aval < 0 ) aval = 0 else if( aval > 255 ) aval = 255;
		var key = (color&0xFFFFFF) | (aval << 24);
		var t = @:privateAccess engine.textureColorCache.get(key);
		if( t != null )
			return t;
		var t = new Texture(1, 1, null);
		t.clear(color, alpha);
		t.realloc = function() t.clear(color, alpha);
		@:privateAccess engine.textureColorCache.set(key, t);
		return t;
	}

	#if !macro

	public static function genDisc( size : Int, color : Int, ?alpha = 1. ) {
		return genTexture(0,size,color,alpha);
	}

	static function genTexture( mode : Int, size : Int, color : Int, alpha : Float ) {
		var engine = h3d.Engine.getCurrent();
		var aval = Std.int(alpha * 255);
		if( aval < 0 ) aval = 0 else if( aval > 255 ) aval = 255;
		color = (color&0xFFFFFF)|(aval<<24);
		var key = ((size << 16) | mode) + "," + color;
		var k = genTextureKeys.get(key);
		var t : Texture = k == null ? null : @:privateAccess engine.resCache.get(k);
		if( t != null )
			return t;
		if( k == null ) {
			k = {};
			genTextureKeys.set(key, k);
		}
		t = new Texture(size,size,[Target]);
		t.realloc = function() drawGenTexture(t,color,mode);
		drawGenTexture(t,color,mode);
		@:privateAccess engine.resCache.set(k, t);
		return t;
	}

	static function drawGenTexture( t : h3d.mat.Texture, color : Int, mode : Int ) {
		var s = new h3d.pass.ScreenFx(new h3d.shader.GenTexture());
		var engine = h3d.Engine.getCurrent();
		s.shader.mode = mode;
		s.shader.color.setColor(color);
		engine.pushTarget(t);
		s.render();
		engine.popTarget();
	}

	#end

	/**
		Returns a default dummy 1x1 black cube texture
	**/
	public static function defaultCubeTexture() {
		var engine = h3d.Engine.getCurrent();
		var t : h3d.mat.Texture = @:privateAccess engine.resCache.get(Texture);
		if( t != null )
			return t;
		t = new Texture(1, 1, [Cube]);
		t.clear(0x202020);
		t.realloc = function() t.clear(0x202020);
		@:privateAccess engine.resCache.set(Texture,t);
		return t;
	}

	static var cubeFaceMatrices = [
		h3d.Matrix.L([0,0,-1,0, 0,-1,0,0, 1,0,0,0]),
		h3d.Matrix.L([0,0,1,0, 0,-1,0,0, -1,0,0,0]),
		h3d.Matrix.L([1,0,0,0, 0,0,1,0, 0,1,0,0]),
		h3d.Matrix.L([1,0,0,0, 0,0,-1,0, 0,-1,0,0]),
		h3d.Matrix.L([1,0,0,0, 0,-1,0,0, 0,0,1,0]),
		h3d.Matrix.L([-1,0,0,0, 0,-1,0,0, 0,0,-1,0]),
	];

	/**
		Returns the matrix transforming `vec3(uv * 2 - 1, 1)` into the direction of the given cube face.
		The matrix is shared and must not be modified.
	**/
	public static function getCubeFaceMatrix( face : Int ) {
		return cubeFaceMatrices[face];
	}

	/**
		Returns a checker texture of size x size, than can be repeated
	**/
	public static function genChecker(size) {
		var engine = h3d.Engine.getCurrent();
		var k = checkerTextureKeys.get(size);
		var t : Texture = k == null ? null : @:privateAccess engine.resCache.get(k);
		if( t != null && !t.isDisposed() )
			return t;
		if( k == null ) {
			k = {};
			checkerTextureKeys.set(size, k);
		}
		var t = new h3d.mat.Texture(size, size, [NoAlloc]);
		t.realloc = allocChecker.bind(t,size);
		@:privateAccess engine.resCache.set(k, t);
		return t;
	}

	static var checkerTextureKeys = new Map<Int,{}>();
	static var noiseTextureKeys = new Map<Int,{}>();
	static var genTextureKeys= new Map<String,{}>();

	public static function genNoise(size) {
		var engine = h3d.Engine.getCurrent();
		var k = noiseTextureKeys.get(size);
		var t : Texture = k == null ? null : @:privateAccess engine.resCache.get(k);
		if( t != null && !t.isDisposed() )
			return t;
		if( k == null ) {
			k = {};
			noiseTextureKeys.set(size, k);
		}
		var t = new h3d.mat.Texture(size, size, [NoAlloc]);
		t.realloc = allocNoise.bind(t,size);
		@:privateAccess engine.resCache.set(k, t);
		return t;
	}

	static function allocNoise( t : h3d.mat.Texture, size : Int ) {
		var p = hxd.Pixels.alloc(size, size, RGBA);
		for( x in 0...size )
			for( y in 0...size ) {
				var n = Std.random(256);
				p.setPixel(x, y, 0xFF000000 | n | (n << 8) | (n << 16));
			}
		t.uploadPixels(p);
		p.dispose();
	}

	static function allocChecker( t : h3d.mat.Texture, size : Int ) {
		var p = hxd.Pixels.alloc(size, size, RGBA);
		p.clear(0xFFFFFFFF);
		for( x in 0...size>>1 )
			for( y in 0...size>>1 ) {
				p.setPixel(x, y, 0xFF000000);
				p.setPixel(x+(size>>1), y+(size>>1), 0xFF000000);
			}
		t.uploadPixels(p);
		p.dispose();
	}
}
