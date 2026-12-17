package h3d.pass;

typedef CascadeParams = {
	var depthBias : Float;
	var slopeBias : Float;
}

typedef CascadeCamera = {
	var view : h3d.Matrix;
	var proj : h3d.Matrix;
	var viewProj : h3d.Matrix;
	var scale : h3d.Vector4;
	var offset : h3d.Vector4;
	var orthoBounds : h3d.col.Bounds;
}

class CascadeShadowMap extends Shadows {

	var cshader : h3d.shader.CascadeShadow;
	var lightCameras : Array<CascadeCamera> = [];
	var currentCascadeIndex = 0;
	var tmpCorners : Array<h3d.Vector> = [for (i in 0...8) new h3d.Vector()];
	var tmpFrustum = new h3d.col.Frustum();
	var casterBounds = new h3d.col.Bounds();
	var cullingView = new h3d.Matrix();
	var cullingFrame = -1;
	var views : Array<h3d.scene.RenderContext.View> = [];

	public var cascadeViewProj = new h3d.Matrix();
	public var params : Array<CascadeParams> = [];
	public var distributionPower : Float = 1.0;
	// minimum count of pixels for an object to be drawn in cascade
	public var minPixelSize : Int = 1;
	public var firstCascadeSize : Float = 10.0;
	public var cascadeDistances : Array<Float> = null;
	public var castingMaxDist : Float = 0.0;
	public var transitionFraction : Float = 0.15;
	public var cascade(default, set) = 1;
	public var highPrecision : Bool = false;
	public function set_cascade(v) {
		if ( v == cascade && lightCameras.length == v )
			return cascade;
		cascade = v;
		cullingFrame = -1;
		lightCameras = [];
		for ( i in 0...cascade )
			lightCameras.push({ view : new h3d.Matrix(), proj : new h3d.Matrix(), viewProj : new h3d.Matrix(), scale : new h3d.Vector4(), offset : new h3d.Vector4(), orthoBounds : new h3d.col.Bounds() });
		return cascade;
	}
	public var debugShader : Bool = false;

	static var debugColors = [0xff0000, 0x00ff00, 0x0000ff, 0xffff00, 0x00ffff, 0xff00ff, 0x000000];

	/**
		Clamp the zFar of the frustum of the camera for bounds calculation
	**/
	public var maxDist = -1.0;

	public function new( light : h3d.scene.Light ) {
		super(light);
		format = R32F;
		lightCamera = new h3d.Camera();
		lightCamera.orthoBounds = new h3d.col.Bounds();
		shader = cshader = new h3d.shader.CascadeShadow();
	}

	override function set_mode(m:Shadows.RenderMode) {
		cshader.enable = m != None && enabled;
		return mode = m;
	}

	override function set_enabled(b:Bool) {
		cshader.enable = b && mode != None;
		return enabled = b;
	}

	public override function getShadowTex() {
		return cshader.cascadeShadowMaps;
	}

	override function needStaticUpdate() { }

	public function getCascadeFar( i : Int ) : Float {
		if( cascadeDistances != null && i < cascadeDistances.length )
			return cascadeDistances[i];
		if( i == 0 )
			return firstCascadeSize;
		var max = maxDist < 0.0 ? ctx.camera.zFar : maxDist;
		return firstCascadeSize + hxd.Math.pow(i / (cascade - 1), distributionPower) * (max - firstCascadeSize);
	}

	function computeNearFar( i : Int, previousFar : Float ) {
		var near = ( i == 0 ) ? 0.0 : previousFar - previousFar * transitionFraction;
		var far = getCascadeFar(i);

		// Not related to scale but let's pack it here to save memory
		lightCameras[i].scale.w = far;

		return {near : near, far : far};
	}

	public function calcCascadeMatrices() {
		var invCamera = ctx.camera.getInverseView();
		var invG = hxd.Math.tan(hxd.Math.degToRad( ctx.camera.fovY ) / 2.0);
		var sInvG = ctx.camera.screenRatio * invG;
		var invLight = lightCamera.getInverseView();
		var camToLight = invCamera.multiplied( lightCamera.mcam );

		inline function computeLightPos( bounds : h3d.col.Bounds, d : Float ) {
			var t = d / size;
			var t2 = t * 2.0;
			return new h3d.Vector(
				hxd.Math.floor((bounds.xMax + bounds.xMin) / t2) * t,
				hxd.Math.floor((bounds.yMax + bounds.yMin) / t2) * t,
				bounds.zMin
			);
		}

		inline function computeCorner(x : Float, y : Float, d : Float, pt : h3d.Vector) {
			pt.set( x * (d * sInvG), y * ( d * invG ), d );
		}

		inline function computeCorners(d, i) {
			computeCorner(-1.0, -1.0, d, tmpCorners[i]);
			computeCorner(-1.0,  1.0, d, tmpCorners[i + 1]);
			computeCorner( 1.0, -1.0, d, tmpCorners[i + 2]);
			computeCorner( 1.0,  1.0, d, tmpCorners[i + 3]);
		}

		inline function computeBounds( bounds : h3d.col.Bounds ) {
			bounds.empty();
			for ( pt in tmpCorners ) {
				pt.transform( camToLight );
				bounds.addPos(pt.x, pt.y, pt.z);
			}
		}

		var nearFar = computeNearFar(0, 0);
		computeCorners(nearFar.near, 0);
		computeCorners(nearFar.far, 4);

		var d0 = hxd.Math.ceil( hxd.Math.max( tmpCorners[0].distance(tmpCorners[7]), tmpCorners[4].distance(tmpCorners[7]) ) );
		var cascadeBounds0 = lightCameras[0].orthoBounds;
		computeBounds( cascadeBounds0 );
		var lightPos0 = computeLightPos(cascadeBounds0, d0);

		var view = lightCameras[0].view;
		view._11 = invLight._11;
		view._12 = invLight._21;
		view._13 = invLight._31;
		view._14 = 0;
		view._21 = invLight._12;
		view._22 = invLight._22;
		view._23 = invLight._32;
		view._24 = 0;
		view._31 = invLight._13;
		view._32 = invLight._23;
		view._33 = invLight._33;
		view._34 = 0;
		view._41 = -lightPos0.x;
		view._42 = -lightPos0.y;
		view._43 = -lightPos0.z;
		view._44 = 1;

		var invD0 = 1 / d0;
		var zDist0 = cascadeBounds0.zMax - cascadeBounds0.zMin;

		inline function getBias( i : Int ) {
			var depthBiasFactor = (params[i] != null ) ? params[i].depthBias : 1.0;
			return 0.00000190734 * depthBiasFactor; // 2^-19 depth offset;
		}

		var proj = lightCameras[0].proj;
		proj.zero();
		proj._11 = invD0;
		proj._22 = invD0;
		proj._33 = 1.0 / (zDist0);
		proj._41 = 0.5;
		proj._42 = 0.5;
		proj._44 = 1.0;

		cascadeViewProj.multiply(view, proj);

		var invD02 = 2.0 * invD0;
		proj._11 = invD02;
		proj._22 = invD02;
		proj._41 = 0.0;
		proj._42 = 0.0;
		proj._43 = getBias(0);

		lightCameras[0].viewProj.multiply(view, proj);

		for ( i in 1...cascade ) {
			nearFar = computeNearFar(i, nearFar.far);
			computeCorners(nearFar.near, 0);
			computeCorners(nearFar.far, 4);

			var d = hxd.Math.ceil( hxd.Math.max( tmpCorners[0].distance(tmpCorners[7]), tmpCorners[4].distance(tmpCorners[7]) ) );
			var cascadeBounds = lightCameras[i].orthoBounds;
			computeBounds( cascadeBounds );
			var lightPos = computeLightPos(cascadeBounds, d);

			var invD = 1.0 / d;
			var d0InvD = d0 * invD;
			var zDist = ( cascadeBounds.zMax - cascadeBounds.zMin );
			var invZDist = 1.0 / zDist;
			var halfMinusD0Inv2D = 0.5 - ( d0 / ( 2.0 * d ) );

			lightCameras[i].scale.x = d0InvD;
			lightCameras[i].scale.y = d0InvD;
			lightCameras[i].scale.z = zDist0 * invZDist;

			lightCameras[i].offset.x = ( lightPos0.x - lightPos.x ) * invD + halfMinusD0Inv2D;
			lightCameras[i].offset.y = ( lightPos0.y - lightPos.y ) * invD + halfMinusD0Inv2D;
			lightCameras[i].offset.z = ( lightPos0.z - lightPos.z ) * invZDist;

			lightCameras[i].view.load(view);
			var view = lightCameras[i].view;
			view._41 = -lightPos.x;
			view._42 = -lightPos.y;
			view._43 = -lightPos.z;

			var proj = lightCameras[i].proj;
			proj.zero();
			var invD2 = 2.0 * invD;

			proj._11 = invD2;
			proj._22 = invD2;
			proj._33 = invZDist;
			proj._43 = getBias(i);
			proj._44 = 1.0;

			lightCameras[i].viewProj.multiply(view, proj);
		}
	}

	public function getCascadeView(i:Int) {
		var i = hxd.Math.imin(i, lightCameras.length - 1);
		return lightCameras[i].view;
	}

	public function getCascadeProj(i:Int) {
		var i = hxd.Math.imin(i, lightCameras.length - 1);
		return lightCameras[i].proj;
	}

	public function getCascadeViewProj(i:Int) {
		var i = hxd.Math.imin(i, lightCameras.length - 1);
		return lightCameras[i].viewProj;
	}

	public function getCascadeOffset(i:Int) {
		var i = hxd.Math.imin(i, lightCameras.length - 1);
		return lightCameras[i].offset;
	}

	public function getCascadeScale(i:Int) {
		var i = hxd.Math.imin(i, lightCameras.length - 1);
		return lightCameras[i].scale;
	}

	function syncCascadeShader(textures : h3d.mat.TextureArray) {
		cshader.DEBUG = debugShader;
		cshader.cascadeViewProj = cascadeViewProj;
		cshader.cascadeTransitionFraction = transitionFraction;
		cshader.cascadeShadowMaps = textures;
		for ( i in 0...cascade ) {
			cshader.cascadeOffsets[i] = lightCameras[i].offset;
			cshader.cascadeScales[i] = lightCameras[i].scale;
			if ( debugShader )
				cshader.cascadeDebugs[i] = h3d.Vector4.fromColor(debugColors[i]);
		}
		cshader.BLEND = transitionFraction > 0.0;
		cshader.cascadeCount = cascade;
		// ESM
		cshader.shadowPower = power;
		cshader.SAMPLING_MODE = samplingKind;

		// PCF
		cshader.pcfScale = pcfScale / textures.width;
	}

	function processShadowMap( passes : h3d.pass.PassList, cascades : h3d.mat.TextureArray, copyTex : h3d.mat.Texture, index : Int, ?sort ) {
		var prevView = @:privateAccess ctx.cameraView;
		var prevProj = @:privateAccess ctx.cameraProj;
		var prevViewProj = @:privateAccess ctx.cameraViewProj;
		@:privateAccess ctx.cameraView = getShadowView();
		@:privateAccess ctx.cameraProj = getShadowProj();
		@:privateAccess ctx.cameraViewProj = getShadowViewProj();

		var tex = copyTex != null ? copyTex : cascades;
		var layer = copyTex != null ? 0 : index;
		if( tex.isDepth() ) {
			ctx.engine.pushDepth(tex, layer);
			ctx.engine.clear(null, 1.0);
		} else {
			ctx.engine.pushTarget(tex, layer);
			ctx.engine.clear(0xFFFFFF, 1.0);
		}
		super.draw(passes, sort);
		ctx.engine.popTarget();

		if( copyTex != null )
			h3d.pass.Copy.run(copyTex, cascades, null, null, index);

		@:privateAccess ctx.cameraView = prevView;
		@:privateAccess ctx.cameraProj = prevProj;
		@:privateAccess ctx.cameraViewProj = prevViewProj;
	}

	override function getShadowView():Matrix {
		return getCascadeView(currentCascadeIndex);
	}

	override function getShadowProj():Matrix {
		return getCascadeProj(currentCascadeIndex);
	}

	override function getShadowViewProj():Matrix {
		return getCascadeViewProj(currentCascadeIndex);
	}

	function updateCascades() {
		var slight = light == null ? ctx.lightSystem.shadowLight : light;
		var ldir = slight == null ? null : @:privateAccess slight.getShadowDirection();
		if( ldir == null )
			lightCamera.target.set(0, 0, -1);
		else {
			lightCamera.target.set(ldir.x, ldir.y, ldir.z);
			lightCamera.target.normalize();
		}
		lightCamera.pos.set();
		lightCamera.orthoBounds.empty();
		lightCamera.update();

		calcCascadeMatrices();

		for (i in 0...cascade)
			lightCamera.orthoBounds.add(lightCameras[i].orthoBounds);
		var zDist = (castingMaxDist > 0.0 ? castingMaxDist : maxDist < 0.0 ? ctx.camera.zFar : maxDist);
		lightCamera.orthoBounds.zMax += zDist;
		lightCamera.orthoBounds.zMin -= zDist;
		lightCamera.update();

		casterBounds.load(lightCamera.orthoBounds);
		cullingView.load(lightCamera.mcam);
		cullingFrame = ctx.frame;
	}

	function getMinCasterSize( i : Int ) {
		var b = lightCameras[i].orthoBounds;
		var dimension = Math.max(b.xMax - b.xMin, b.yMax - b.yMin);
		return ( dimension * hxd.Math.clamp(minPixelSize, 0, size) ) / size;
	}

	public function prepareCulling( ctx : h3d.scene.RenderContext ) {
		setContext(ctx);
		if( cullingFrame != ctx.frame )
			updateCascades();
	}

	public function getCullingView() : h3d.Matrix {
		return cullingView;
	}

	public function getCasterBounds( i : Int, bounds : h3d.col.Bounds ) : Float {
		bounds.load(lightCameras[i].orthoBounds);
		bounds.zMin = casterBounds.zMin;
		return i == 0 ? 0.0 : getMinCasterSize(i);
	}

	public function getView( i : Int ) : h3d.scene.RenderContext.View {
		var view = views[i];
		if( view == null ) {
			view = new h3d.scene.RenderContext.View(i + 1);
			views[i] = view;
		}
		view.frustum = lightCamera.frustum;
		return view;
	}

	public dynamic function customCullPasses(passes : h3d.pass.PassList, frustum : h3d.col.Frustum, i : Int, minSize : Float) {
		if ( minSize > 0.0 && i > 0 ) {
			passes.filter(function(p) {
				var mb = Std.downcast(p.obj, h3d.scene.MeshBatch);
				var col = p.obj.cullingCollider;
				return if( mb != null && @:privateAccess mb.instanced.primitive.getBounds().dimension() < minSize ) false;
					else if( col == null ) true;
					else if ( col.dimension() < minSize ) false;
					else col.inFrustum(frustum);
			});
		} else
			cullPasses(passes, function(col) return col.inFrustum(lightCamera.frustum));
	}

	override function draw( passes, ?sort ) {
		if( !enabled )
			return;

		if( !filterPasses(passes) )
			return;

		var prevView = ctx.currentView;
		updateCascades();

		cullPasses(passes, function(col) return col.inFrustum(lightCamera.frustum));
		var p = passes.save();

		var casterZMin = casterBounds.zMin;
		var depthFormat : hxd.PixelFormat = highPrecision ? Depth32 : Depth16;
		var renderToDepthArray = ctx.engine.driver.hasFeature(DepthTextureArray);
		var arrayFormat : hxd.PixelFormat = renderToDepthArray ? depthFormat : R32F;
		var cascades : h3d.mat.TextureArray = cast ctx.textures.allocTarget("cascadeShadowMaps", size, size, false, arrayFormat, [IsArray], cascade);
		// Bilinear depth only make sense if we use sample compare to get weighted shadow occlusion which we doesn't support yet.
		cascades.filter = Nearest;
		var copyTex = null;
		if( !renderToDepthArray ) {
			copyTex = ctx.textures.allocTarget("cascadeShadowMap", size, size, false, depthFormat);
			copyTex.filter = Nearest;
		}
		ctx.engine.setDepthClamp(true);
		for (i in 0...cascade) {
			ctx.scene.mark("cascade "+i);
			currentCascadeIndex = i;

			var param = params[i];
			var slopeScaledBias = (param != null) ? param.slopeBias : 0;
			ctx.engine.setDepthBias(0, slopeScaledBias);

			var lc = lightCameras[i];
			var dimension = getMinCasterSize(i);
			lightCamera.orthoBounds.load(lc.orthoBounds);
			lightCamera.orthoBounds.zMin = casterZMin;
			lightCamera.update();
			ctx.setCurrentView(getView(i));
			customCullPasses(passes, lightCamera.frustum, i, dimension);
			processShadowMap( passes, cascades, copyTex, i, sort);
			passes.load(p);
		}
		ctx.scene.mark("Shadows");
		ctx.engine.setDepthClamp(false);
		ctx.engine.setDepthBias(0, 0);
		syncCascadeShader(cascades);

		ctx.setCurrentView(prevView);

		#if editor
		drawDebug();
		#end
	}

	function drawDebug() {
		if( g == null ) {
			g = new h3d.scene.Graphics(ctx.scene);
			g.name = "cascadeFrustumDebug";
			g.material.mainPass.setPassName("overlay");
			g.ignoreBounds = true;
		}
		if ( !debug )
			return;
		g.clear();

		for ( i in 0...cascade )
			drawBounds(lightCameras[i].viewProj.getInverse(), debugColors[i]);
	}
}