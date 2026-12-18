package h3d.pass;

enum CubeFaceFlag {
	Right;
	Left;
	Back;
	Front;
	Top;
	Bottom;
}

class CubeShadowMap extends Shadows {

	var mergePass = new h3d.pass.ScreenFx(new h3d.shader.MinMaxShader.CubeMinMaxShader());
	public var faceMask(default, null) : haxe.EnumFlags<CubeFaceFlag>;
	var linearDepth = new h3d.shader.LinearShadowDepth();

	public function new( light : h3d.scene.Light ) {
		super(light);
		lightCamera = new h3d.Camera();
		lightCamera.screenRatio = 1.0;
		lightCamera.fovY = 90;

		faceMask.set(Front);
		faceMask.set(Back);
		faceMask.set(Top);
		faceMask.set(Bottom);
		faceMask.set(Left);
		faceMask.set(Right);
	}

	override function set_size(s) {
		return super.set_size(s);
	}

	override function dispose() {
		super.dispose();
		if( tmpTex != null) tmpTex.dispose();
	}

	override function processShaders( p : h3d.pass.PassObject, shaders : hxsl.ShaderList ) {
		return ctx.allocShaderList(linearDepth, super.processShaders(p, shaders));
	}

	override function saveStaticData() {
		if( mode != Mixed && mode != Static )
			return null;
		if( staticTexture == null )
			throw "Data not computed";

		var buffer = new haxe.io.BytesBuffer();
		buffer.addInt32(staticTexture.width);

		for(i in 0 ... 6){
			var bytes = haxe.zip.Compress.run(staticTexture.capturePixels(i).bytes,9);
			buffer.addInt32(bytes.length);
			buffer.add(bytes);
		}

		return buffer.getBytes();
	}

	function createStaticTexture() : h3d.mat.Texture {
		if( staticTexture != null && staticTexture.width == size && staticTexture.width == size && staticTexture.format == format )
			return staticTexture;
		if( staticTexture != null )
			staticTexture.dispose();
		staticTexture = new h3d.mat.Texture(size, size, [Target, Cube], format);
		staticTexture.name = "staticTexture";
		staticTexture.preventAutoDispose();
		staticTexture.realloc = null;
		return staticTexture;
	}

	override function loadStaticData( bytes : haxe.io.Bytes ) {
		if( (mode != Mixed && mode != Static) || bytes == null || bytes.length == 0 )
			return false;
		var buffer = new haxe.io.BytesInput(bytes);
		var size = buffer.readInt32();
		if( size != this.size )
			return false;

		var faces = [];
		for( i in 0 ... 6 ) {
			var len = buffer.readInt32();
			var data = haxe.zip.Uncompress.run(buffer.read(len));
			if( data.length != hxd.Pixels.calcDataSize(size, size, format) )
				return false;
			faces.push(new hxd.Pixels(size, size, data, format));
		}
		createStaticTexture();
		for( i in 0 ... 6 )
			staticTexture.uploadPixels(faces[i], 0, i);
		updateCamera();
		syncShader(staticTexture);

		return true;
	}

	var tmpTex : h3d.mat.Texture;
	override function createDefaultShadowMap() {
		if( tmpTex != null)
			return tmpTex;
		tmpTex = new h3d.mat.Texture(1,1, [Target,Cube], format);
		tmpTex.name = "defaultCubeShadowMap";
		tmpTex.realloc = null;
		clear(tmpTex);
		return tmpTex;
	}

	inline function clear( t : h3d.mat.Texture, layer = -1 ) {
		if( format == RGBA )
			t.clear(0xFFFFFF, layer);
		else
			t.clearF(1, 1, 1, 1, layer);
	}

	function updateLightCameraNearFar(light : h3d.scene.Light) {
	}

	override function updateCamera() {
		var absPos = light.getAbsPos();
		lightCamera.pos.set(absPos.tx, absPos.ty, absPos.tz);
		updateLightCameraNearFar(light);
	}

	override function updateCullingViews() {
		for( i in 0...6 ) {
			if( !faceMask.has(CubeFaceFlag.createByIndex(i)) )
				continue;
			lightCamera.setCubeMap(i);
			lightCamera.update();
			addCullingView(getView(i), lightCamera.m);
		}
	}

	function createCollider(light : h3d.scene.Light) : h3d.col.Collider {
		return null;
	}

	function cull(lightCollider : h3d.col.Collider, col : h3d.col.Collider) {
		return false;
	}

	var clearDepthColor = new h3d.Vector4(1,1,1,1);
	var nullOne : Null<Float> = 1;

	override function draw( passes : h3d.pass.PassList, ?sort ) {
		if( !enabled )
			return;

		syncCamera();
		if( !filterPasses(passes) )
			return;

		if( passes.isEmpty() ) {
			syncEarlyExit();
			return;
		}

		var lightCollider = createCollider(light);
		cullPasses(passes,function(col) return cull(lightCollider, col));

		if( passes.isEmpty() ) {
			syncEarlyExit();
			return;
		}

		var computingStatic = ctx.computingStatic || updateStatic;

		var texture = computingStatic ? createStaticTexture() : ctx.textures.allocTarget("pointShadowMap", size, size, false, format, [Cube]);
		// For depth test only, shared between faces.
		var depth = ctx.textures.allocTransientTarget("pointShadowDepth", size, size, false, Depth32);
		texture.depthBuffer = depth;

		var prevFar = @:privateAccess ctx.cameraFar;
		var prevPos = @:privateAccess ctx.cameraPos;
		var prevView = @:privateAccess ctx.cameraView;
		var prevProj = @:privateAccess ctx.cameraProj;
		var prevViewProj = @:privateAccess ctx.cameraViewProj;
		var prevCurrentView = ctx.currentView;

		for( i in 0...6 ) {
			// Shadows on the current face is disabled
			if( !faceMask.has(CubeFaceFlag.createByIndex(i)) ) {
				clear(texture, i);
				continue;
			}

			lightCamera.setCubeMap(i);
			lightCamera.update();

			var save = passes.save();
			cullPasses(passes, function(col) return col.inFrustum(lightCamera.frustum));
			if( passes.isEmpty() ) {
				passes.load(save);
				clear(texture, i);
				continue;
			}

			ctx.engine.pushTarget(texture, i);
			format == RGBA ? ctx.engine.clear(0xFFFFFF, nullOne) : ctx.engine.clearF(clearDepthColor, nullOne);

			@:privateAccess ctx.cameraView = getShadowView();
			@:privateAccess ctx.cameraProj = getShadowProj();
			@:privateAccess ctx.cameraViewProj = getShadowViewProj();
			@:privateAccess ctx.cameraFar = lightCamera.zFar;
			@:privateAccess ctx.cameraPos = lightCamera.pos;
			ctx.setCurrentView(getView(i));

			super.draw(passes,sort);
			passes.load(save);
			ctx.engine.popTarget();
		}

		ctx.setCurrentView(prevCurrentView);
		@:privateAccess ctx.cameraFar = prevFar;
		@:privateAccess ctx.cameraPos = prevPos;
		@:privateAccess ctx.cameraView = prevView;
		@:privateAccess ctx.cameraProj = prevProj;
		@:privateAccess ctx.cameraViewProj = prevViewProj;
		texture.depthBuffer = null;
		ctx.textures.releaseTransientTarget(depth);

		// Blur is applied even if there's no shadows - TO DO : remove the useless blur pass
		if( blur.radius > 0 )
			blur.apply(ctx, texture);

		if( mode == Mixed && !computingStatic )
			syncShader(merge(texture));
		else
			syncShader(texture);

		updateStatic = false;
	}

	function merge( dynamicTex : h3d.mat.Texture ) : h3d.mat.Texture{
		if ( staticTexture == null || staticTexture.isDisposed() )
			return dynamicTex;
		if ( staticTexture.width != dynamicTex.width )
			throw "Static shadow map doesnt match dynamic shadow map";
		var merge = ctx.textures.allocTarget("mergedPointShadowMap", size, size, false, format, [Cube]);
		for( i in 0 ... 6 ) {
			if( !faceMask.has(CubeFaceFlag.createByIndex(i)) ) continue;
			mergePass.shader.texA = dynamicTex;
			mergePass.shader.texB = staticTexture;
			mergePass.shader.mat = h3d.mat.Texture.getCubeFaceMatrix(i);
			ctx.engine.pushTarget(merge, i);
			mergePass.render();
			ctx.engine.popTarget();
		}
		return merge;
	}

	override function computeStatic( passes : h3d.pass.PassList ) {
		if( mode != Static && mode != Mixed )
			return;
		draw(passes);
	}
}