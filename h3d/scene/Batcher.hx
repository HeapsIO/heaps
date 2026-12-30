package h3d.scene;

/** Batcher API **/

@:allow(h3d.scene.Batcher)
class ObjectInstance {
	public var meshes : Array<MeshInstance>;
	public var materials : Array<MaterialInstance>;
	public var draws : Array<DrawInstance>;
	function new(meshes : Array<MeshInstance>, materials : Array<MaterialInstance>, draws : Array<DrawInstance>) {
		this.meshes = meshes;
		this.materials = materials;
		this.draws = draws;
	}
}

@:allow(h3d.scene.Batcher)
class BatchLibrary {
	var primitives : Array<h3d.prim.BatchPrimitive> = [];
	var maxUploadSize : Int;
	var isDynamic : Bool = true;

	public function new(isDynamic = true, maxUploadSize = -1) {
		this.maxUploadSize = maxUploadSize;
		this.isDynamic = isDynamic;
	}

	function getPrimitive( format : hxd.BufferFormat ) {
		for ( p in primitives )
			if ( p.vertexFormat == format )
				return p;
		var p = new h3d.prim.BatchPrimitive(format, isDynamic, maxUploadSize);
		primitives.push(p);
		return p;
	}

	public function addModel( m : h3d.prim.HMDModel ) {
		var prim = getPrimitive(@:privateAccess m.data.vertexFormat);
		prim.addModel(m);
	}

	public function addPolygon( m : h3d.prim.Polygon ) {
		var prim = getPrimitive(m.getBufferFormat());
		prim.addModel(m);
	}

	public function dispose() {
		for ( p in primitives )
			p.dispose();
		primitives.resize(0);
	}
}

@:allow(h3d.scene.Batcher)
class BatchGroup {
	var batcher : Batcher;
	var groupID : Int;

	public inline function new(b:Batcher, groupID : Int) {
		batcher = b;
		this.groupID = groupID;
	}

	public inline function emitInstance( obj : ObjectInstance, worldPosition : h3d.Matrix, syncID : Int = 0 ) {
		batcher.emitInstance( obj, worldPosition, syncID, groupID );
	}

	public inline function reserveInstances( obj : ObjectInstance, count : Int ) {
		batcher.reserveInstances( obj, count, groupID );
	}

	public inline function remove() {
		if ( batcher != null) {
			batcher.removeGroup(this);
			batcher = null;
		}
	}
}

@:allow(h3d.scene.Batch, h3d.scene.BatchPass)
class Batcher extends h3d.scene.Object {
	public static var renderDisabled = false;
	public static var lightCulling = true;
	public var shadowMaxDistance = -1.0;
	public var shadowCameraFrustumCulling = false; // Aggressive culling inside Shadow passes, using player camera frustum
	public var hzbCulling = false;
	public var dispatchPass : String = null;
	public var isRelative : Bool = false;
	public var syncShader : SyncShaderInterface;
	var applyTransformShader : h3d.shader.ApplyTransformShader;

	var highestGroupID = 1;
	var freeGroupIDs : Array<Int> = [];
	var groups : Array<BatchGroup> = [];

	var batches : Array<Batch> = [];
	var primToBatch : Map<h3d.prim.BatchPrimitive, Int> = [];
	var library : BatchLibrary;
	var shouldDisposeLibrary : Bool = false;

	var renderer : h3d.scene.Renderer;
	var globalShaders : Map<String, Array<hxsl.Shader>>;
	var syncEvent : String;
	var emitEvent : String;

	static final COMMAND_FMT = hxd.BufferFormat.make([{ name : "", type : DVec4 }, { name : "", type : DFloat }]);
	static final VIEW_FMT = hxd.BufferFormat.make([
		{ name : "planeStart", type : DFloat },
		{ name : "planeCount", type : DFloat },
		{ name : "maxDistance", type : DFloat },
		{ name : "minSize", type : DFloat },
		{ name : "testCameraFrustum", type : DFloat },
		{ name : "testHzb", type : DFloat },
		{ name : "writeFeedback", type : DFloat },
		{ name : "padding", type : DFloat },
	]);
	static final PASS_INFOS_FMT = hxd.BufferFormat.make([
		{ name : "firstThreadGroup", type : DFloat },
		{ name : "instanceCount", type : DFloat },
		{ name : "paramsSize", type : DFloat },
		{ name : "modelViewPos", type : DFloat },
		{ name : "viewStart", type : DFloat },
		{ name : "viewCount", type : DFloat },
		{ name : "commandOffset", type : DFloat },
		{ name : "countOffset", type : DFloat },
		{ name : "subMeshInfos", type : DFloat },
		{ name : "lodInfos", type : DFloat },
		{ name : "instancesData", type : DFloat },
		{ name : "instancesInfos", type : DFloat },
		{ name : "subPartInfos", type : DFloat },
		{ name : "textureHandlePos", type : DFloat },
		{ name : "textureHandleCount", type : DFloat },
		{ name : "padding", type : DFloat },
	]);
	var commandBuilder = new BatchCommandBuilder();
	var passLookupBytes : haxe.io.Bytes;
	var passInfosBytes : haxe.io.Bytes;
	var viewData = new hxd.FloatBuffer();
	var viewKeys : Array<h3d.scene.RenderContext.View> = [];
	var viewPlaneData = new hxd.FloatBuffer();
	var zeros : haxe.io.Bytes;
	var command = new h3d.impl.InstanceBuffer();

	static inline var BUFFERS_SHRINK_FRAMES = 60;
	var passLookup : h3d.Buffer;
	var passInfos : h3d.Buffer;
	var views : h3d.Buffer;
	var viewPlanes : h3d.Buffer;
	var commands : h3d.Buffer;
	var counts : h3d.Buffer;
	var buffersOversizedFrames = 0;

	var lightViews : Array<h3d.scene.RenderContext.View> = [];

	function collectLightViews( ctx : h3d.scene.RenderContext, staticPasses : Bool ) {
		var light = @:privateAccess ctx.lights;
		while( light != null ) {
			var shadows = Std.downcast(light, h3d.scene.pbr.Light)?.shadows;
			light = light.next;
			if( shadows == null )
				continue;
			shadows.setContext(ctx);
			var drawn = switch( shadows.getDrawnPasses() ) {
			case None: false;
			case Dynamic: true;
			case Static: staticPasses;
			case Mixed: !staticPasses;
			}
			if( !drawn )
				continue;
			shadows.prepareCulling();
			for( view in shadows.cullingViews )
				lightViews.push(view);
		}
	}

	function getViewSlot( view : h3d.scene.RenderContext.View, viewStart : Int, viewCount : Int ) : Int {
		for ( i in 1...viewCount )
			if ( viewKeys[viewStart + i] == view )
				return i;
		return 0;
	}

	public function hasSyncIDs() : Bool {
		return (syncShader != null && syncShader.hasSyncIDs());
	}

	public function addShader( s : hxsl.Shader, pass = "" ) {
		if( globalShaders == null )
			globalShaders = [];
		var shaders = globalShaders.get(pass);
		if( shaders == null ) {
			shaders = [];
			globalShaders.set(pass, shaders);
		}
		shaders.push(s);
		for( b in batches )
			for( p in @:privateAccess b.passes )
				if( pass == "" )
					p.pass.addShader(s);
				else if( p.pass.name == pass )
					@:privateAccess p.pass.addSelfShader(s);
	}

	public function removeShader( s : hxsl.Shader, pass = "" ) {
		if( globalShaders == null )
			return;
		var shaders = globalShaders.get(pass);
		if( shaders == null )
			return;
		if( shaders.remove(s) )
			for( b in batches )
				for( p in @:privateAccess b.passes )
					if( pass == "" || p.pass.name == pass)
						p.pass.removeShader(s);
	}

	public function new( parent : h3d.scene.Object, renderer : h3d.scene.Renderer, library : BatchLibrary = null ) {
		if ( !h3d.Engine.getCurrent().driver.hasFeature(Bindless) )
			throw "h3d.scene.Batcher requires Bindless support.";
		super(parent);
		shouldDisposeLibrary = library == null;
		this.library = shouldDisposeLibrary ? new BatchLibrary() : library;
		this.renderer = renderer;
		ignoreCollide = true;
	}

	function getBatchID( format : hxd.BufferFormat ) {
		var prim = library.getPrimitive(format);
		var batchID = primToBatch.get(prim);
		if ( batchID != null )
			return batchID;
		var batchID = batches.length;
		batches.push(new Batch(this, prim));
		primToBatch.set(prim, batchID);
		return batchID;
	}

	public function addInstance( obj : h3d.scene.Object, recChildren : Bool = true ) : ObjectInstance {
		var meshes = [];
		var materials = [];
		var draws = [];
		var invPos = obj.getInvPos();
		inline function processMesh( m : h3d.scene.Mesh ) {
			var fmt : hxd.BufferFormat = null;
			var hmd = Std.downcast(m.primitive, h3d.prim.HMDModel);
			if ( hmd != null )
				fmt = @:privateAccess hmd.data.vertexFormat;
			else {
				var poly = Std.downcast(m.primitive, h3d.prim.Polygon);
				if (poly != null)
					fmt = poly.getBufferFormat();
			}
			if ( fmt != null ) {
				var batchID = getBatchID(fmt);
				var batch = batches[batchID];

				var materialStart = materials.length;
				var drawStart = draws.length;
				var meshMaterials = m.getMeshMaterials();
				for ( mat in meshMaterials )
					materials.push(batch.addMaterial(mat, draws, renderer));

				if ( draws.length > drawStart ) {
					var subMeshID = batch.addModel(m);
					var meshInstance = new MeshInstance(m.getAbsPos() * invPos, batchID, subMeshID, materialStart, meshMaterials.length);
					meshes.push(meshInstance);
				} else
					materials.resize(materialStart);
			}
		}

		if ( recChildren )
			for ( m in obj.getMeshes() )
				processMesh(m);
		else {
			var m = Std.downcast(obj, h3d.scene.Mesh);
			if ( m != null )
				processMesh(m);
		}
		return new ObjectInstance(meshes, materials, draws);
	}

	public function createGroup() : BatchGroup {
		var groupID = freeGroupIDs.length > 0 ? freeGroupIDs.pop() : highestGroupID++;
		var group = new BatchGroup(this, groupID);
		groups.push(group);
		return group;
	}

	public function removeGroup(group : BatchGroup) {
		var groupID = group.groupID;
		groups.remove(group);
		freeGroupIDs.push(groupID);
		for (b in batches)
			b.disposeGroup(groupID);
	}

	public function reserveInstances( instance : ObjectInstance, count : Int, groupID : Int = 0 ) {
		for ( mesh in instance.meshes )
			batches[mesh.batchID].reserve(mesh, instance.materials, instance.draws, count, groupID);
	}

	var tmpMat = new h3d.Matrix();
	public function emitInstance( instance : ObjectInstance, worldPosition : h3d.Matrix, syncID : Int = 0, groupID : Int = 0 ) {
		for ( mesh in instance.meshes ) {
			var batch = batches[mesh.batchID];
			tmpMat.multiply3x4(mesh.relPos, worldPosition);
			batch.emitMesh( mesh, instance.materials, instance.draws, tmpMat, syncID, groupID );
		}
	}

	public function showSource( m : h3d.scene.Mesh, visible : Bool ) {
		m.culled = !visible;
		m.inheritCulled = visible;
		for ( mat in m.getMeshMaterials() )
			for ( p in mat.getPasses() )
				if ( p.isStatic )
					p.culled = !visible;
	}

	function syncGPU(ctx : h3d.scene.RenderContext) {
		if ( syncEvent == null )
			syncEvent = "Sync " + (name ?? "Batcher");
		ctx.engine.driver.beginEvent(syncEvent);
		for ( b in batches )
			b.syncGPU(ctx);
		ctx.engine.driver.endEvent();
	}

	function prepareCulling( ctx : h3d.scene.RenderContext ) : Int @:privateAccess {
		var hasStaticShadow = false, hasDynamicShadow = false, hasCamera = false, needsFeedback = false;
		var passCount = 0;
		var threadGroupCount = 0;
		var maxInstanceCount = 0;
		for( b in batches ) {
			for( p in b.passes ) {
				if( p.totalInstanceCount == 0 )
					continue;
				p.uploadInstances();
				passCount++;
				threadGroupCount += (p.totalInstanceCount + 63) >> 6;
				if( !p.isShadowPass )
					hasCamera = true;
				else if( p.pass.isStatic )
					hasStaticShadow = true;
				else
					hasDynamicShadow = true;
				if( p.textureHandlePos.length > 0 && p.textureHandles != null )
					needsFeedback = true;
				maxInstanceCount = hxd.Math.imax(p.totalInstanceCount, maxInstanceCount);
			}
		}
		var starts = ctx.engine.mem.getInstanceStarts(maxInstanceCount);
		for( b in batches )
			if( b.totalInstanceCount > 0 )
				b.updateDrawBuffers(starts);

		var fb = needsFeedback ? ctx.getStreamingFeedback() : null;
		var feedback = fb != null && fb.isActive();
		var hzb = hzbCulling && hasCamera;

		var viewCount = 0, viewPlaneCount = 0;
		inline function addView( planeCount : Int, maxDistance : Float, minSize : Float, testCameraFrustum : Bool, testHzb : Bool, writeFeedback : Bool ) {
			var pos = viewCount * VIEW_FMT.stride;
			viewData.grow(pos + VIEW_FMT.stride);
			viewData[pos++] = haxe.io.FPHelper.i32ToFloat(viewPlaneCount);
			viewData[pos++] = haxe.io.FPHelper.i32ToFloat(planeCount);
			viewData[pos++] = maxDistance;
			viewData[pos++] = minSize;
			viewData[pos++] = testCameraFrustum ? 1 : 0;
			viewData[pos++] = testHzb ? 1 : 0;
			viewData[pos++] = writeFeedback ? 1 : 0;
			viewKeys[viewCount] = null;
			return viewCount++;
		}
		inline function addPlane( p : h3d.col.Plane ) {
			var pos = viewPlaneCount++ * 4;
			viewPlaneData.grow(pos + 4);
			viewPlaneData[pos++] = p.nx;
			viewPlaneData[pos++] = p.ny;
			viewPlaneData[pos++] = p.nz;
			viewPlaneData[pos++] = p.d;
		}

		var shadowDistance = shadowMaxDistance > 0.0 ? shadowMaxDistance : -1.0;
		inline function addShadowViews( staticPasses : Bool, hasPasses : Bool ) {
			lightViews.resize(0);
			if( hasPasses && lightCulling )
				collectLightViews(ctx, staticPasses);
			var first = addView(0, shadowDistance, 0.0, shadowCameraFrustumCulling, false, lightViews.length == 0);
			for( view in lightViews ) {
				var f = view.frustum;
				var v = addView(f.checkNearFar ? 6 : 4, shadowDistance, view.minSize, shadowCameraFrustumCulling, false, true);
				viewKeys[v] = view;
				addPlane(f.pleft);
				addPlane(f.pright);
				addPlane(f.ptop);
				addPlane(f.pbottom);
				if( f.checkNearFar ) {
					addPlane(f.pnear);
					addPlane(f.pfar);
				}
			}
			return first;
		}
		var cameraView = addView(0, -1.0, 0.0, true, hzb, true);
		var staticShadowView = addShadowViews(true, hasStaticShadow);
		var dynamicShadowView = addShadowViews(false, hasDynamicShadow);

		if( passLookupBytes == null || passLookupBytes.length < threadGroupCount << 2 )
			passLookupBytes = haxe.io.Bytes.alloc(hxd.impl.Allocator.roundPOT(threadGroupCount) << 2);
		if( passInfosBytes == null || passInfosBytes.length < passCount * PASS_INFOS_FMT.strideBytes )
			passInfosBytes = haxe.io.Bytes.alloc(hxd.impl.Allocator.roundPOT(passCount) * PASS_INFOS_FMT.strideBytes);
		static var handles : Array<h3d.BufferHandle> = [];
		handles.resize(0);
		inline function handleOf( b : h3d.Buffer ) {
			var h = b.getHandle();
			handles.push(h);
			return h.handle;
		}

		var pos = 0, passIndex = 0, threadGroup = 0, commandCount = 0, countCount = 0, anyFeedback = false;
		for( b in batches ) {
			for( p in b.passes ) {
				if( p.totalInstanceCount == 0 ) {
					p.viewCommandCount = -1;
					continue;
				}
				var count = p.totalInstanceCount;
				var viewStart = cameraView, passViews = staticShadowView - cameraView;
				if( p.isShadowPass && p.pass.isStatic ) {
					viewStart = staticShadowView;
					passViews = dynamicShadowView - staticShadowView;
				} else if( p.isShadowPass ) {
					viewStart = dynamicShadowView;
					passViews = viewCount - dynamicShadowView;
				}
				var handlePos = feedback ? p.getTextureHandlePos(fb) : null;
				for( k in 0...(count + 63) >> 6 )
					passLookupBytes.setInt32((threadGroup + k) << 2, passIndex);
				passInfosBytes.setInt32(pos++ << 2, threadGroup);
				passInfosBytes.setInt32(pos++ << 2, count);
				passInfosBytes.setInt32(pos++ << 2, p.batchShader.paramsSize);
				passInfosBytes.setInt32(pos++ << 2, p.modelViewPos);
				passInfosBytes.setInt32(pos++ << 2, viewStart);
				passInfosBytes.setInt32(pos++ << 2, passViews);
				passInfosBytes.setInt32(pos++ << 2, commandCount);
				passInfosBytes.setInt32(pos++ << 2, countCount);
				passInfosBytes.setInt32(pos++ << 2, handleOf(p.primitive.gpuSubMeshInfos));
				passInfosBytes.setInt32(pos++ << 2, handleOf(p.primitive.gpuLodInfos));
				passInfosBytes.setInt32(pos++ << 2, handleOf(p.instancesData));
				passInfosBytes.setInt32(pos++ << 2, handleOf(p.instancesInfos));
				passInfosBytes.setInt32(pos++ << 2, handleOf(p.primitive.gpuSubPartInfos));
				passInfosBytes.setInt32(pos++ << 2, handlePos == null ? 0 : handleOf(handlePos));
				passInfosBytes.setInt32(pos++ << 2, handlePos == null ? 0 : p.textureHandlePos.length);
				passInfosBytes.setInt32(pos++ << 2, 0);
				passIndex++;
				threadGroup += (count + 63) >> 6;
				p.commandOffset = commandCount;
				p.countOffset = countCount;
				p.viewCommandCount = count;
				p.viewStart = viewStart;
				p.viewCount = passViews;
				commandCount += passViews * count;
				countCount += passViews;
				if ( handlePos != null )
					anyFeedback = true;
			}
		}
		if( pos != passCount * PASS_INFOS_FMT.stride )
			throw "assert";

		reserveBuffers(threadGroupCount, passCount, viewCount, viewPlaneCount, commandCount, countCount);
		passLookup.uploadBytes(passLookupBytes, 0, threadGroupCount);
		passInfos.uploadBytes(passInfosBytes, 0, passCount);
		views.uploadFloats(viewData, 0, viewCount);
		viewPlanes.uploadFloats(viewPlaneData, 0, viewPlaneCount);
		if( zeros == null || zeros.length < countCount << 2 )
			zeros = haxe.io.Bytes.alloc(hxd.impl.Allocator.roundPOT(countCount) << 2);
		counts.uploadBytes(zeros, 0, countCount);

		var s = commandBuilder;
		s.passLookup = passLookup;
		s.passInfos = passInfos;
		s.views = views;
		s.viewPlanes = viewPlanes;
		s.commandBuffer = commands;
		s.countBuffer = counts;
		s.IS_RELATIVE = isRelative;
		s.worldMatrix = getAbsPos();
		s.frustum = ctx.getCameraFrustumBuffer();
		s.meshLodScale = ctx.meshLodScale;
		s.ENABLE_HZB_CULLING = hzb;
		if( hzb ) {
			s.hzb = ctx.hzb;
			s.hzbSize.set(ctx.hzb.width, ctx.hzb.height);
		}
		s.ENABLE_STREAMING_FEEDBACK = anyFeedback;
		if( anyFeedback ) {
			s.streamingFeedback = fb.getBuffer();
			s.feedbackSize = fb.getSize();
		}
		ctx.selectBufferHandles(handles);
		return threadGroupCount;
	}

	function reserveBuffers( threadGroupCount : Int, passCount : Int, viewCount : Int, planeCount : Int, commandCount : Int, countCount : Int ) {
		var oversized = commands != null && hxd.Math.imax(commandCount, 64) * 2 < commands.vertices;
		buffersOversizedFrames = oversized ? buffersOversizedFrames + 1 : 0;
		if( buffersOversizedFrames > BUFFERS_SHRINK_FRAMES )
			disposeBuffers();
		var alloc = hxd.impl.Allocator.get();
		inline function fit( b : h3d.Buffer, count : Int, format : hxd.BufferFormat, flags : hxd.impl.Allocator.BufferFlags ) {
			if( b != null && b.vertices >= count )
				return b;
			if( b != null )
				alloc.disposeBuffer(b);
			return alloc.allocBuffer(hxd.impl.Allocator.roundPOT(hxd.Math.imax(count, 64)), format, flags);
		}
		passLookup = fit(passLookup, threadGroupCount, hxd.BufferFormat.INDEX32, Uniform);
		passInfos = fit(passInfos, passCount, PASS_INFOS_FMT, Uniform);
		views = fit(views, viewCount, VIEW_FMT, Uniform);
		viewPlanes = fit(viewPlanes, planeCount, hxd.BufferFormat.VEC4_DATA, Uniform);
		commands = fit(commands, commandCount, COMMAND_FMT, UniformReadWrite);
		counts = fit(counts, countCount, hxd.BufferFormat.INDEX32, UniformReadWrite);
	}

	function disposeBuffers() {
		var alloc = hxd.impl.Allocator.get();
		inline function tryDispose(b : h3d.Buffer) { if( b != null ) alloc.disposeBuffer(b); }
		tryDispose(passLookup);
		tryDispose(passInfos);
		tryDispose(views);
		tryDispose(viewPlanes);
		tryDispose(commands);
		tryDispose(counts);
		passLookup = passInfos = views = viewPlanes = commands = counts = null;
		buffersOversizedFrames = 0;
	}

	function emitGPU( ctx : h3d.scene.RenderContext, threadGroupCount : Int ) {
		if( emitEvent == null )
			emitEvent = "Emit " + (name ?? "Batcher");
		ctx.engine.driver.beginEvent(emitEvent);
		var offset = 0;
		while( offset < threadGroupCount ) {
			var count = hxd.Math.imin(threadGroupCount - offset, 65535);
			commandBuilder.threadGroupOffset = offset;
			ctx.computeDispatch(commandBuilder, count, false);
			offset += count;
		}
		ctx.engine.driver.endEvent();
	}

	override function emit( ctx : h3d.scene.RenderContext ) {
		if ( renderDisabled )
			return;
		var maxInstanceCount = 0;
		for ( b in batches ) {
			if ( b.totalInstanceCount == 0 )
				continue;
			b.uploadPrimitive(ctx);
			for ( p in @:privateAccess b.passes )
				maxInstanceCount = hxd.Math.imax(p.totalInstanceCount, maxInstanceCount);
		}

		if ( maxInstanceCount == 0 )
			return;
		ctx.engine.mem.getInstanceStarts(maxInstanceCount);

		if ( isRelative ) {
			if ( applyTransformShader == null ) {
				applyTransformShader = new h3d.shader.ApplyTransformShader();
				applyTransformShader.invTransform = new h3d.Matrix();
				applyTransformShader.transform = new h3d.Matrix();
				applyTransformShader.prevTransform = new h3d.Matrix();
				addShader(applyTransformShader);
			}
			var absPos = getAbsPos();
			applyTransformShader.invTransform.initInverse(absPos);
			applyTransformShader.transform.load(absPos);
			applyTransformShader.prevTransform.load(prevAbsPos ?? absPos);
		} else if ( applyTransformShader != null ) {
			removeShader(applyTransformShader);
			applyTransformShader = null;
		}

		for ( batchID => b in batches )
			b.emit(ctx, batchID);
		ctx.emitDispatch(this, dispatchPass);
	}

	override function dispatch( ctx : h3d.scene.RenderContext ) {
		if ( syncShader != null ) {
			syncGPU(ctx);
			ctx.memoryBarrier();
		}
		var threadGroupCount = prepareCulling(ctx);
		emitGPU(ctx, threadGroupCount);
	}

	override function draw(ctx : h3d.scene.RenderContext ) {
		batches[ctx.drawPass.index & 0xFFFF].draw(ctx);
	}

	public function dump( path : String = "batcher_dump.txt" ) @:privateAccess {
		var sb = new StringBuf();
		var primLines : Array<{format : String, hmds : Array<String>, refCount : Int}> = [];
		var primitives = library.primitives;
		for ( i => p in primitives ) {
			var format = '\n\t$i) ${p.vertexFormat.toString()}';
			var hmds = [];
			for ( m in p.models) {
				var hmd = Std.downcast(m, h3d.prim.HMDModel);
				if ( hmd != null )
					hmds.push("\n\t\t" + hmd.lib.resource.entry.path + " - " + hmd.model.getObjectName());
				else
					hmds.push("\n\t\t polygon");
			}
			primLines.push({format:format, hmds:hmds, refCount:0});
		}

		var lines : Array<{ prim : Int, pass : String, shaders : String, count : Int, batchShader : hxsl.BatchShader }> = [];
		for ( b in batches ) {
			var primId = primitives.indexOf(b.primitive);
			primLines[primId].refCount += b.totalInstanceCount;
			for ( bp in b.passes ) {
				var shaderNames = [ for (s in bp.shaders) { Type.getClassName(Type.getClass(s)).split(".").pop() + ':${s.constBits}'; } ].join("+");
				lines.push({ prim: primId, pass: bp.pass.name, shaders: shaderNames, count: bp.totalInstanceCount, batchShader:bp.batchShader });
			}
		}
		lines.sort((a, b) -> b.count - a.count);

		sb.add("Primitives:");
		for (l in primLines) {
			sb.add('${l.format} (${l.refCount} refCount)');
			for ( hmd in l.hmds )
				sb.add(hmd);
		}

		sb.add("\n\nGlobal shaders:");
		if( globalShaders == null )
			sb.add("\n\tnone");
		else
			for( p => shaders in globalShaders )
				sb.add('\n\t${p==""?"all":p}: ${[ for( s in shaders ) { Type.getClassName(Type.getClass(s)).split(".").pop() + ':${s.constBits}'; } ].join("+")}');

		sb.add("\n\nCOUNT\tPASS\tPRIMITIVE\tSHADERS\tPARAMS SIZE");
		for ( l in lines ) {
			sb.add('\n${l.count}\t${l.pass}\t${l.prim}\t${l.shaders}\t${l.batchShader.paramsSize * 16}B');
			var p = l.batchShader.params;
			while ( p != null ) {
				sb.add('\n\t${p.name}');
				p = p.next;
			}
		}
		#if (sys || nodejs)
		sys.io.File.saveContent(path, sb.toString());
		#else
		trace(sb.toString());
		#end
	}

	override function onRemove() {
		super.onRemove();
		for ( b in batches)
			b.dispose();
		disposeBuffers();
		if ( shouldDisposeLibrary )
			library.dispose();
		groups.resize(0);
		batches.resize(0);
		freeGroupIDs.resize(0);
		primToBatch.clear();
		highestGroupID = 1;
	}
}

class BaseSync extends hxsl.Shader {
	static var SRC = {
		@param var instancesData : RWBuffer<Vec4>;
		@param var instanceStride : Int;
		@param var modelViewOffset : Int;
		@param var instanceCount : Int;
		@param var syncIDs : StorageBuffer<Int>;

		function getModelView( id : Int ) : Mat4 {
			var modelViewPos = id * instanceStride + modelViewOffset;
			return mat4(
				instancesData[modelViewPos + 0],
				instancesData[modelViewPos + 1],
				instancesData[modelViewPos + 2],
				instancesData[modelViewPos + 3],
			);
		}

		function fillModelView( id : Int, modelView : Mat4 ) {
			var modelViewPos = id * instanceStride + modelViewOffset;
			instancesData[modelViewPos + 0] = modelView[0];
			instancesData[modelViewPos + 1] = modelView[1];
			instancesData[modelViewPos + 2] = modelView[2];
			instancesData[modelViewPos + 3] = modelView[3];
		}
	}
}

interface SyncShaderInterface {
	var instancesData(get,set) : h3d.Buffer;
	var instanceStride(get,set) : Int;
	var modelViewOffset(get,set) : Int;
	var instanceCount(get,set) : Int;
	var syncIDs(get,set) : h3d.Buffer;
	public function hasSyncIDs() : Bool;
}

/** Batcher Implementation **/

@:allow(h3d.scene.Batcher)
private class MeshInstance {
	public var relPos : h3d.Matrix;
	public var batchID : Int;
	public var subMeshID : Int;
	public var materialStart : Int;
	public var materialCount : Int;
	function new(relPos: h3d.Matrix, batchID : Int, subMeshID : Int, materialStart : Int, materialCount : Int) {
		this.relPos = relPos;
		this.batchID = batchID;
		this.subMeshID = subMeshID;
		this.materialStart = materialStart;
		this.materialCount = materialCount;
	}
}

@:allow(h3d.scene.Batch)
private class MaterialInstance {
	public var drawStart : Int;
	public var drawCount : Int;

	function new( drawStart : Int, drawCount : Int ) {
		this.drawStart = drawStart;
		this.drawCount = drawCount;
	}
}

@:allow(h3d.scene.Batch)
private class DrawInstance {
	public var shaderData : ShaderData;
	public var passID : Int;

	function new(shaderData : ShaderData, passID : Int) {
		this.shaderData = shaderData;
		this.passID = passID;
	}
}

@:allow(h3d.scene.BatchPass)
private class ShaderData {
	public var data : hxd.FloatBuffer;
	public var bufferHandles : Array<h3d.BufferHandle>;
	public var textureHandles : Array<h3d.mat.TextureHandle>;
	function new() {}
}

@:allow(h3d.scene.GroupData, h3d.scene.BatchPass)
private class Batch {
	public var batcher : h3d.scene.Batcher;
	public var primitive : h3d.prim.BatchPrimitive;

	public var totalInstanceCount : Int;
	public var instancesDirty : Bool;

	public var needLogicNormal : Bool = false;
	var passes : Array<BatchPass> = [];
	var groups : Array<GroupData> = [];
	var drawBuffers : Array<h3d.Buffer> = [];
	var drawFormats : hxd.BufferFormat.MultiFormat;

	public function new( b : Batcher, prim : h3d.prim.BatchPrimitive ) {
		batcher = b;
		primitive = prim;
	}

	public function addModel( mesh : h3d.scene.Mesh ) : Int {
		return primitive.addModel(cast mesh.primitive);
	}

	function findPassID( globals : hxsl.Globals, shaders : hxsl.ShaderList, pass : h3d.mat.Pass ) : Int {
		for ( i => bp in passes ) @:privateAccess {
			if ( pass.bits == bp.pass.bits && pass.isStatic == bp.pass.isStatic && pass.name == bp.pass.name && pass.layer == bp.pass.layer ) {
				var sl = shaders;
				var sIdx = 0;
				var shaderCount = bp.shaders.length;
				while ( sl != null && sIdx < shaderCount ) {
					var s1 = sl.s;
					var s2 = bp.shaders[sIdx];
					s1.updateConstants(globals);
					s2.updateConstants(globals);
					if ( s1.instance.id != s2.instance.id )
						break;
					sIdx++;
					sl = sl.next;
				}
				if ( sIdx == bp.shaders.length )
					return i;
			}
		}
		return -1;
	}

	public function addMaterial( m : h3d.mat.Material, draws : Array<DrawInstance>, renderer : h3d.scene.Renderer ) : MaterialInstance {
		var globals = @:privateAccess renderer.ctx.globals;
		var drawStart = draws.length;
		for ( p in m.getPasses() ) @:privateAccess {
			if ( p.culled )
				continue;
			var shaders = p.getShadersRec();
			var passID = findPassID(globals, shaders, p);
			if ( passID < 0 ) {
				passID = passes.length;
				passes.push( new BatchPass(renderer, this, p, primitive) );
			}
			var bp = passes[passID];
			var shaderData = bp.getShaderData(shaders);
			draws.push(new DrawInstance(shaderData, passID));
		}
		return new MaterialInstance(drawStart, draws.length - drawStart);
	}

	function getGroup( groupID : Int ) {
		var group = groups[groupID];
		if ( group == null ) {
			group = new GroupData(this);
			groups[groupID] = group;
		}
		return group;
	}

	public function reserve( mesh : MeshInstance, materials : Array<MaterialInstance>, draws : Array<DrawInstance>, count : Int, groupID : Int ) {
		getGroup(groupID).reserve(materials, draws, mesh.materialStart, mesh.materialCount, count);
	}

	public function emitMesh( mesh : MeshInstance, materials : Array<MaterialInstance>, draws : Array<DrawInstance>, worldPosition : h3d.Matrix, syncID : Int, groupID : Int ) {
		var group = getGroup(groupID);

		instancesDirty = true;
		totalInstanceCount++;

		group.emitMesh(primitive, mesh.subMeshID, materials, draws, mesh.materialStart, mesh.materialCount, worldPosition, syncID);
	}

	public function uploadPrimitive(ctx : h3d.scene.RenderContext) {
		if ( primitive.gpuSubMeshInfos == null || primitive.gpuSubMeshInfos.isDisposed() )
			primitive.alloc(ctx.engine);
		if ( needLogicNormal )
			primitive.addLogicNormal();
	}

	public function disposeGroup(groupID : Int) {
		groups[groupID]?.dispose();
	}

	public function syncGPU(ctx : h3d.scene.RenderContext) {
		for ( i => p in passes ) {
			if ( p.totalInstanceCount == 0 )
				continue;
			p.syncGPU(ctx);
		}
	}

	public function emit( ctx : h3d.scene.RenderContext, batchID : Int ) {
		if ( totalInstanceCount == 0 )
			return;

		for ( i => p in passes ) {
			if ( p.totalInstanceCount == 0 )
				continue;
			ctx.emitPass(p.pass, batcher).index = i << 16 | batchID;
		}
	}

	public function updateDrawBuffers( starts : h3d.Buffer ) @:privateAccess {
		var streams = primitive.buffers;
		var streamCount = streams == null ? 1 : streams.length;
		var dirty = drawBuffers.length != streamCount + 1 || drawBuffers[0] != starts;
		for ( i in 0...streamCount )
			dirty = dirty || drawBuffers[i + 1] != (streams == null ? primitive.buffer : streams[i]);
		if ( !dirty )
			return;
		drawBuffers = streams == null ? [starts, primitive.buffer] : [starts].concat(streams);
		drawFormats = hxd.BufferFormat.MultiFormat.make([for ( b in drawBuffers ) b.format]);
	}

	public function draw( ctx : h3d.scene.RenderContext ) {
		passes[ctx.drawPass.index >> 16].draw(ctx, drawFormats, drawBuffers);
	}

	public function dispose() {
		for (p in passes)
			p.dispose();
		passes.resize(0);
		for ( g in groups )
			g?.dispose();
		groups.resize(0);
		if ( totalInstanceCount != 0 )
			throw "Instance leak in batcher";
		totalInstanceCount = 0;
		instancesDirty = false;
		needLogicNormal = false;
	}
}

private class GroupData {
	var emitDatas : Array<EmitData> = [];
	var batch : Batch;

	public var instanceCount(default, null) = 0;

	public function new( b : Batch ) {
		batch = b;
	}

	inline function getEmitData( passID : Int ) {
		var emitData = emitDatas[passID];
		if ( emitData == null ) {
			emitData = new EmitData(batch.passes[passID]);
			emitDatas[passID] = emitData;
		}
		return emitData;
	}

	public function reserve( materials : Array<MaterialInstance>, draws : Array<DrawInstance>, materialStart : Int, materialCount : Int, count : Int ) {
		for ( i in materialStart...materialStart + materialCount ) {
			var m = materials[i];
			for ( j in m.drawStart...m.drawStart + m.drawCount )
				getEmitData(draws[j].passID).reserve(count);
		}
	}

	public function emitMesh( primitive : h3d.prim.BatchPrimitive, subMeshID : Int, materials : Array<MaterialInstance>, draws : Array<DrawInstance>, materialStart : Int, materialCount : Int, worldPosition : h3d.Matrix, syncID : Int ) {
		instanceCount++;

		var subMesh = primitive.subMeshes[subMeshID];
		var subPartStart = subMesh.subPartStart;
		for ( i in 0...materialCount ) {
			var m = materials[materialStart + i];
			var subPartID = subPartStart + i * subMesh.lodCount;
			for ( j in m.drawStart...m.drawStart + m.drawCount ) {
				var draw = draws[j];
				getEmitData(draw.passID).emitInstance(subMeshID, subPartID, draw.shaderData, worldPosition, syncID );
			}
		}
	}

	public function dispose() {
		for ( e in emitDatas ) {
			if ( e == null )
				continue;
			e.dispose();
			if ( instanceCount < e.instanceCount )
				throw "assert";
			instanceCount -= e.instanceCount;
		}
		emitDatas.resize(0);
		batch.instancesDirty = true;
		if ( batch.totalInstanceCount < instanceCount )
			throw "assert";
		batch.totalInstanceCount -= instanceCount;
		instanceCount = 0;
	}
}

private class BatchCommandBuilder extends hxsl.Shader {
	static var SRC = {
		@const var IS_RELATIVE : Bool;
		@const var ENABLE_HZB_CULLING : Bool;
		@const var ENABLE_STREAMING_FEEDBACK : Bool;

		@global var camera : {
			var position : Vec3;
			var proj : Mat4;
			var view : Mat4;
			var zNear : Float;
			var zFar : Float;
		}

		@param var passLookup : StorageBuffer<Int>;
		@param var threadGroupOffset : Int;
		@param var passInfos : StorageBuffer<{
			firstThreadGroup : Int,
			instanceCount : Int,
			paramsSize : Int,
			modelViewPos : Int,
			viewStart : Int,
			viewCount : Int,
			commandOffset : Int,
			countOffset : Int,
			subMeshInfos : Int,
			lodInfos : Int,
			instancesData : Int,
			instancesInfos : Int,
			subPartInfos : Int,
			textureHandlePos : Int,
			textureHandleCount : Int,
			padding : Float
		}>;
		@param var views : StorageBuffer<{
			planeStart : Int,
			planeCount : Int,
			maxDistance : Float,
			minSize : Float,
			testCameraFrustum : Bool,
			testHzb : Bool,
			writeFeedback : Bool,
			padding : Float
		}>;
		@param var viewPlanes : StorageBuffer<Vec4>;
		@param var countBuffer : RWBuffer<Int>;
		@param var commandBuffer : RWBuffer<Int>;

		@param var worldMatrix : Mat4;
		@param var frustum : Buffer<Vec4, 6>;
		@param var meshLodScale : Float = 1.0;

		@param var hzb : Sampler2D;
		@param var hzbSize : Vec2;

		@param var streamingFeedback : RWBuffer<Int>;
		@param var feedbackSize : Int;

		var subMeshInfos : StorageBuffer<Float>; // 8 per sub mesh : bounds center, lodStart, bounds half extents, lodCount
		var lodInfos : StorageBuffer<Float>; // min screen ratio
		var instancesData : StorageBuffer<Float>;
		var instancesInfos : StorageBuffer<Int>; // subMeshID(16 bits) + subPartID(16 bits)
		var subPartInfos : StorageBuffer<Int>; // 2 per sub part : indexCount, indexStart
		var textureHandlePos : StorageBuffer<Int>;

		function loadMatrix( pos : Int ) : Mat4 {
			return mat4(
				vec4(instancesData[pos + 0], instancesData[pos + 1], instancesData[pos + 2], instancesData[pos + 3]),
				vec4(instancesData[pos + 4], instancesData[pos + 5], instancesData[pos + 6], instancesData[pos + 7]),
				vec4(instancesData[pos + 8], instancesData[pos + 9], instancesData[pos + 10], instancesData[pos + 11]),
				vec4(instancesData[pos + 12], instancesData[pos + 13], instancesData[pos + 14], instancesData[pos + 15])
			);
		}

		function computeScreenRatio( distToCam : Float, radius : Float ) : Float {
			var screenMultiple = max(0.5 * camera.proj[0][0], 0.5 * camera.proj[1][1]);
			var screenRadius = screenMultiple * radius / max(1.0, distToCam);
			return 2.0 * screenRadius * meshLodScale;
		}

		function selectHzbMip( uvMin : Vec2, uvMax : Vec2 ) : Float {
			var texelSize = (uvMax - uvMin) * hzbSize;
			var mip = max(0.0, ceil(log2(max(texelSize.x, texelSize.y))));
			var finerMip = max(mip - 1.0, 0.0);
			var finerMipSize = max(vec2(1.0), floor(hzbSize / pow(vec2(2.0), vec2(finerMip))));
			var finerTexelSpan = floor(uvMax * finerMipSize) - floor(uvMin * finerMipSize);
			var selectedMip = finerTexelSpan.x <= 1.0 && finerTexelSpan.y <= 1.0 ? finerMip : mip;
			return clamp(selectedMip, 0.0, log2(max(hzbSize.x, hzbSize.y)));
		}

		function emitCommand( commandID : Int, indexCount : Int, startIndex : Int, instanceID : Int ) {
			var pos = commandID * 5;
			commandBuffer[pos + 0] = indexCount;
			commandBuffer[pos + 1] = 1;
			commandBuffer[pos + 2] = startIndex;
			commandBuffer[pos + 3] = 0;
			commandBuffer[pos + 4] = instanceID;
		}

		function writeStreamingFeedback( handlePosBuffer : Int, handleCount : Int, paramsPos : Int ) {
			if( handleCount > 0 ) {
				resolveBuffer(handlePosBuffer, textureHandlePos);
				for( i in 0...handleCount ) {
					var srv = floatBitsToInt(instancesData[paramsPos + textureHandlePos[i]]);
					if( srv < feedbackSize && streamingFeedback[srv] == 0 )
						streamingFeedback[srv] = 1;
				}
			}
		}

		function main() {
			setLayout(64, 1, 1);
			var threadGroup = computeVar.workGroup.x + threadGroupOffset;
			var pass = passInfos[passLookup[threadGroup]];
			var instanceID = (threadGroup - pass.firstThreadGroup) * 64 + computeVar.localInvocationIndex;
			if ( instanceID >= pass.instanceCount )
				return;

			resolveBuffer(pass.subMeshInfos, subMeshInfos);
			resolveBuffer(pass.lodInfos, lodInfos);
			resolveBuffer(pass.instancesData, instancesData);
			resolveBuffer(pass.instancesInfos, instancesInfos);
			resolveBuffer(pass.subPartInfos, subPartInfos);

			var paramsPos = instanceID * pass.paramsSize * 4;
			var modelView = loadMatrix(paramsPos + pass.modelViewPos);
			var scale = vec3(
				length(vec3(modelView[0].x,modelView[1].x,modelView[2].x)),
				length(vec3(modelView[0].y,modelView[1].y,modelView[2].y)),
				length(vec3(modelView[0].z,modelView[1].z,modelView[2].z))
			);
			if ( dot(scale, scale) < 1e-12 )
				return;

			var infos = instancesInfos[instanceID];
			var subMeshPos = (infos >> 16) * 8;
			var bbCenter = vec3(subMeshInfos[subMeshPos + 0], subMeshInfos[subMeshPos + 1], subMeshInfos[subMeshPos + 2]);
			var lodStart : Int = floatBitsToInt(subMeshInfos[subMeshPos + 3]);
			var bbHalfExtents = vec3(subMeshInfos[subMeshPos + 4], subMeshInfos[subMeshPos + 5], subMeshInfos[subMeshPos + 6]);
			var lodCount : Int = floatBitsToInt(subMeshInfos[subMeshPos + 7]);

			var localCenter = vec4(bbCenter, 1.0);
			var position = vec3(dot(modelView[0], localCenter), dot(modelView[1], localCenter), dot(modelView[2], localCenter));

			if ( IS_RELATIVE ) {
				position = position * worldMatrix.mat3x4();
				var worldScale = vec3(
					length(vec3(worldMatrix[0].x,worldMatrix[1].x,worldMatrix[2].x)),
					length(vec3(worldMatrix[0].y,worldMatrix[1].y,worldMatrix[2].y)),
					length(vec3(worldMatrix[0].z,worldMatrix[1].z,worldMatrix[2].z))
				);
				scale *= worldScale;
			}

			var boundingSphere = length(bbHalfExtents) * max(scale.x,max(scale.y, scale.z));

			var boxAxes = [
				vec3(modelView[0].x, modelView[1].x, modelView[2].x) * bbHalfExtents.x,
				vec3(modelView[0].y, modelView[1].y, modelView[2].y) * bbHalfExtents.y,
				vec3(modelView[0].z, modelView[1].z, modelView[2].z) * bbHalfExtents.z
			];
			if ( IS_RELATIVE ) {
				@unroll for ( i in 0...3 )
					boxAxes[i] = boxAxes[i] * worldMatrix.mat3();
			}

			var distToCam = length(camera.position - position.xyz);
			var screenRatio = computeScreenRatio(distToCam, boundingSphere);
			var lodSelected : Int = 0;
			for ( i in 0...lodCount ) {
				var minScreenRatio = lodInfos[lodStart + i];
				if ( screenRatio > minScreenRatio )
					break;
				lodSelected++;
			}
			if ( lodSelected >= lodCount )
				return;

			var subPartPos = ((infos & 0xFFFF) + lodSelected) * 2;
			var indexCount : Int = subPartInfos[subPartPos + 0];
			var indexStart : Int = subPartInfos[subPartPos + 1];

			var inCameraFrustum = true;
			@unroll for( i in 0...6 ) {
				var plane = frustum[i];
				var extent = abs(dot(plane.xyz, boxAxes[0])) + abs(dot(plane.xyz, boxAxes[1])) + abs(dot(plane.xyz, boxAxes[2]));
				if( (dot(plane.xyz, position) - plane.w) < -extent )
					inCameraFrustum = false;
			}

			var feedback = false;
			for( v in 0...pass.viewCount ) {
				var view = views[pass.viewStart + v];
				var visible = (!view.testCameraFrustum || inCameraFrustum) && (view.maxDistance <= 0.0 || distToCam <= view.maxDistance);
				var maxExtent = 0.0;
				for( p in 0...view.planeCount ) {
					var plane = viewPlanes[view.planeStart + p];
					var extent = abs(dot(plane.xyz, boxAxes[0])) + abs(dot(plane.xyz, boxAxes[1])) + abs(dot(plane.xyz, boxAxes[2]));
					if( (dot(plane.xyz, position) - plane.w) < -extent )
						visible = false;
					maxExtent = max(maxExtent, extent);
				}
				if( 2.0 * maxExtent < view.minSize )
					visible = false;
				if( ENABLE_HZB_CULLING && visible && view.testHzb ) {
					var posView = vec4(position, 1.0) * camera.view;
					var viewAxes = [ boxAxes[0] * camera.view.mat3(), boxAxes[1] * camera.view.mat3(), boxAxes[2] * camera.view.mat3() ];
					var depthView = posView.z - (abs(viewAxes[0].z) + abs(viewAxes[1].z) + abs(viewAxes[2].z));
					if ( depthView > camera.zNear ) {
						var objDepthMin = (camera.zFar * (depthView - camera.zNear)) / (depthView * (camera.zFar - camera.zNear));

						var cornerSigns = [
							vec3(-1, -1, -1), vec3(1, -1, -1), vec3(-1, 1, -1), vec3(1, 1, -1),
							vec3(-1, -1, 1), vec3(1, -1, 1), vec3(-1, 1, 1), vec3(1, 1, 1)
						];
						var uvMin = vec2(1e30);
						var uvMax = vec2(-1e30);
						@unroll for ( i in 0...8 ) {
							var sign = cornerSigns[i];
							var corner = posView.xyz + viewAxes[0] * sign.x + viewAxes[1] * sign.y + viewAxes[2] * sign.z;
							var screenPos = vec4(corner, 1.0) * camera.proj;
							var cornerUV = screenToUv(screenPos.xy / screenPos.w);
							uvMin = min(uvMin, cornerUV);
							uvMax = max(uvMax, cornerUV);
						}

						uvMin = saturate(uvMin);
						uvMax = saturate(uvMax);
						var mip = selectHzbMip(uvMin, uvMax);
						var mipSize = max(vec2(1.0), floor(hzbSize / pow(vec2(2.0), vec2(mip))));

						var aabbCornersUVSpace = [ uvMin, vec2(uvMax.x, uvMin.y), vec2(uvMin.x, uvMax.y), uvMax ];
						var depth = 0.0;
						@unroll for ( i in 0...4 ) {
							var cornerPos = ivec2(clamp(aabbCornersUVSpace[i] * mipSize, vec2(0.0), mipSize - vec2(1.0)));
							var cornerDepth = hzb.fetchLod(cornerPos, int(mip)).x;
							depth = max(depth, cornerDepth);
						}

						if ( objDepthMin > depth )
							visible = false;
					}
				}
				if( visible ) {
					var slot = atomicAdd(countBuffer, pass.countOffset + v, 1);
					emitCommand(pass.commandOffset + v * pass.instanceCount + slot, indexCount, indexStart, instanceID);
					if( view.writeFeedback )
						feedback = true;
				}
			}
			if( ENABLE_STREAMING_FEEDBACK && feedback )
				writeStreamingFeedback(pass.textureHandlePos, pass.textureHandleCount, paramsPos);
		}
	}
}

@:allow(h3d.scene.EmitData)
private class BatchPass {
	static var shaderPerInstCache : Map<Int, Array<String>> = [];

	static final PASS_INSTANCES_INFOS_FMT = hxd.BufferFormat.make([{ name : "flags", type : DFloat }]); // flags = subPartID(16 bits) + subMeshID(16 bits)

	static final modelViewID = hxsl.Globals.allocID("global.modelView");
	static final modelViewInverseID = hxsl.Globals.allocID("global.modelViewInverse");
	static final previousModelViewID = hxsl.Globals.allocID("global.previousModelView");

	public var primitive : h3d.prim.BatchPrimitive;
	public var pass : h3d.mat.Pass;
	public var batchShader : hxsl.BatchShader;
	public var shaders : Array<hxsl.Shader>;
	var batcher : Batcher;
	var isShadowPass = false;
	var modelViewPos : Int = -1;
	var modelViewInversePos : Int = -1;
	var previousModelViewPos : Int = -1;

	var hasSyncIDs = false;

	public var totalInstanceCount(default, null) = 0;
	var toEmit : Array<EmitData> = [];
	var instancesDirty = false;
	var instancesData : h3d.Buffer;
	var instancesInfos : h3d.Buffer;
	var instancesFormat : hxd.BufferFormat;
	var syncIDs : h3d.Buffer;

	var commandOffset = 0;
	var countOffset = 0;
	var viewCommandCount = -1;
	var viewStart = 0;
	var viewCount = 0;

	var bufferHandles : Array<h3d.BufferHandle>;
	var textureHandles : Array<h3d.mat.TextureHandle>;
	var textureHandlePos : Array<Int> = [];
	var textureHandlePosBuffer : h3d.Buffer;

	public function new(renderer : h3d.scene.Renderer, batch : Batch, p : h3d.mat.Pass, prim : h3d.prim.BatchPrimitive) @:privateAccess {
		primitive = prim;
		hasSyncIDs = batch.batcher.hasSyncIDs();
		var output = renderer.getPassByName(p.name);
		if( output == null )
			throw "Unknown pass " + p.name;

		pass = p.clone();
		var sl = pass.getShadersRec();

		var shaderLinker = output.output;
		var rt = shaderLinker.compileShaders(renderer.ctx.globals, sl, Default);
		batch.needLogicNormal = batch.needLogicNormal || rt.getInputFormat().hasInput("logicNormal");
		batcher = batch.batcher;

		var shaderVisited : Map<String, Bool> = [];
		var forcedPerInstance = [];
		for ( s in sl ) {
			var si = s.instance;
			var name = si.shader.name;
			if ( shaderVisited.exists(name) )
				continue;
			shaderVisited.set(name, true);
			var params = shaderPerInstCache.get(si.id);
			if (params == null) {
				params = [];
				for ( v in si.shader.vars ) {
					if ( v.kind != Param || !v.type.match(TSampler(_)|TInt|TFloat|TVec(_)|TBuffer(TInt|TFloat, _, _)) )
						continue;
					params.push(v.name);
				}
				shaderPerInstCache.set(si.id, params);
			}
			if ( params.length == 0 )
				continue;
			forcedPerInstance.push({ shader: name, params : params });
		}
		// perInstance needs to be in reverse order ?
		forcedPerInstance.reverse();
		batchShader = shaderLinker.shaderCache.makeBatchShader(rt, sl, new hxsl.Cache.BatchInstanceParams(forcedPerInstance));
		batchShader.Batch_UseStorage = true;
		batchShader.Batch_HasOffset = true;
		batchShader.constBits = 1 << 1 | 1 << 0;
		batchShader.updateConstants(null);

		shaders = [];
		while( sl != null ) {
			shaders.push(sl.s);
			sl = sl.next;
		}

		pass.addSelfShader(batchShader);
		pass.batchMode = true;
		pass.dynamicParameters = false;
		if ( batcher.globalShaders != null ) {
			var shaders = batcher.globalShaders.get("");
			if ( shaders != null )
				for ( s in shaders )
					pass.addShader(s);
			shaders = batcher.globalShaders.get(pass.name);
			if ( shaders != null )
				for ( s in shaders )
					pass.addSelfShader(s);
		}
		isShadowPass = pass.name == "shadow";
		var p = batchShader.params;
		while ( p != null ) {
			var g = p.perObjectGlobal;
			if ( g != null ) {
				if ( g.gid == modelViewID )
					modelViewPos = p.pos;
				else if ( g.gid == modelViewInverseID )
					modelViewInversePos = p.pos;
				else if ( g.gid == previousModelViewID )
					previousModelViewPos = p.pos;
				else
					throw "Unsupported global param " + g.path;
			} else if ( p.type.match(TTextureHandle | TSampler(_)) ) {
				textureHandlePos.push(p.pos);
			}
			p = p.next;
		}
	}

	public function getShaderData( sl : hxsl.ShaderList ) : ShaderData {
		var sd = new ShaderData();
		var p = batchShader.params;
		var shaders = [null/*link shader*/];
		while( sl != null ) {
			shaders.push(sl.s);
			sl = sl.next;
		}
		var shaderData = new hxd.FloatBuffer(batchShader.paramsSize * 4);
		while ( p != null ) {
			if( p.perObjectGlobal != null ) {
				if ( p.perObjectGlobal.gid != modelViewID && p.perObjectGlobal.gid != modelViewInverseID && p.perObjectGlobal.gid != previousModelViewID )
					throw "Unsupported global param " + p.perObjectGlobal.path;
				p = p.next;
				continue;
			}
			var bufLoader = new hxd.FloatBufferLoader(shaderData, p.pos);
			var curShader = shaders[p.instance];
			switch( p.type ) {
			case TVec(size, _):
				switch( size ) {
				case 2:
					var v : h3d.Vector = curShader.getParamValue(p.index);
					bufLoader.loadVec2(v);
				case 3:
					var v : h3d.Vector = curShader.getParamValue(p.index);
					bufLoader.loadVec3(v);
				case 4:
					var v : h3d.Vector4 = curShader.getParamValue(p.index);
					bufLoader.loadVec4(v);
				}
			case TFloat:
				bufLoader.loadFloat(curShader.getParamFloatValue(p.index));
			case TInt:
				bufLoader.loadInt(Std.int(curShader.getParamFloatValue(p.index)));
			case TMat4:
				var m : h3d.Matrix = curShader.getParamValue(p.index);
				bufLoader.loadMatrix(m);
			case TBufferHandle:
				if ( sd.bufferHandles == null )
					sd.bufferHandles = [];
				var h : h3d.BufferHandle = curShader.getParamValue(p.index);
				if ( sd.bufferHandles.indexOf(h) < 0 )
					sd.bufferHandles.push(h);
				bufLoader.loadInt(h.handle);
			case TBuffer(_):
				if ( sd.bufferHandles == null )
					sd.bufferHandles = [];
				var b : h3d.Buffer = curShader.getParamValue(p.index);
				if ( b == null )
					throw "Null buffer for per instance param " + p.name + " of " + curShader;
				var h = b.getHandle();
				if ( sd.bufferHandles.indexOf(h) < 0 )
					sd.bufferHandles.push(h);
				bufLoader.loadInt(h.handle);
			case TTextureHandle:
				if ( sd.textureHandles == null )
					sd.textureHandles = [];
				var h : h3d.mat.TextureHandle = curShader.getParamValue(p.index);
				if ( sd.textureHandles.indexOf(h) < 0 )
					sd.textureHandles.push(h);
				bufLoader.loadInt(h.handle.low);
				bufLoader.loadInt(h.handle.high);
			case TSampler(dim, arr):
				if ( sd.textureHandles == null )
					sd.textureHandles = [];
				var t : h3d.mat.Texture = curShader.getParamValue(p.index);
				if ( t == null ) {
					t = switch ( dim ) {
					case T2D if ( arr ):
						h3d.mat.TextureArray.defaultArrayTexture();
					case T2D:
						var color = h3d.mat.Defaults.loadingTextureColor;
						h3d.mat.Texture.fromColor(color, (color >>> 24) / 255);
					case TCube if ( !arr ):
						h3d.mat.Texture.defaultCubeTexture();
					case T3D:
						h3d.mat.Texture3D.default3DTexture();
					default:
						throw "Null texture for per instance param " + p.name + " of " + curShader;
					}
				}
				var h = t.getHandle();
				if ( sd.textureHandles.indexOf(h) < 0 )
					sd.textureHandles.push(h);
				bufLoader.loadInt(h.handle.low);
				bufLoader.loadInt(h.handle.high);
			default:
				throw "Unsupported per instance type "+p.type;
			}
			p = p.next;
		}
		sd.data = shaderData;
		return sd;
	}

	public function uploadInstances() {
		if ( !instancesDirty )
			return;
		instancesDirty = false;
		var alloc = hxd.impl.Allocator.get();

		inline function allocBuffer(size, format, flags) {
			return alloc.allocBuffer(hxd.impl.Allocator.roundPOT(size), format, flags);
		}

		var realloc = false;
		var instanceDataSize = totalInstanceCount * batchShader.paramsSize;
		if ( instancesData == null || instancesData.vertices < instanceDataSize ) {
			if ( instancesData != null )
				alloc.disposeBuffer(instancesData);
			instancesData = allocBuffer( instanceDataSize, hxd.BufferFormat.VEC4_DATA, UniformReadWrite );
			realloc = true;
		}
		batchShader.Batch_StorageBuffer = instancesData;

		if ( hasSyncIDs ) {
			if ( syncIDs == null || syncIDs.vertices < totalInstanceCount ) {
				if ( syncIDs != null )
					alloc.disposeBuffer(syncIDs);
				syncIDs = allocBuffer( totalInstanceCount, hxd.BufferFormat.INDEX32, Uniform );
				realloc = true;
			}
		}

		if ( instancesInfos == null || instancesInfos.vertices < totalInstanceCount ) {
			if ( instancesInfos != null )
				alloc.disposeBuffer(instancesInfos);
			instancesInfos = allocBuffer( totalInstanceCount, PASS_INSTANCES_INFOS_FMT, Uniform );
			realloc = true;
		}

		var instanceCursor = 0;
		if ( bufferHandles != null )
			bufferHandles.resize(0);
		if ( textureHandles != null )
			textureHandles.resize(0);
		for ( ed in toEmit ) {
			if ( ed.bufferHandles != null ) {
				if ( bufferHandles == null )
					bufferHandles = [];
				for ( bh in ed.bufferHandles )
					if ( bufferHandles.indexOf(bh) < 0 )
						bufferHandles.push(bh);
			}
			if ( ed.textureHandles != null ) {
				if ( textureHandles == null )
					textureHandles = [];
				for ( th in ed.textureHandles )
					if ( textureHandles.indexOf(th) < 0 )
						textureHandles.push(th);
			}

			var first = ( realloc || ed.uploadCursor != instanceCursor ) ? 0 : ed.uploadedCount;
			var count = ed.instanceCount - first;
			if ( count > 0 ) {
				var stride = batchShader.paramsSize;
				instancesData.uploadFloats( ed.instancesData, first * stride * 4, count * stride, (instanceCursor + first) * stride );
				instancesInfos.uploadBytes( ed.instancesInfos, first * PASS_INSTANCES_INFOS_FMT.strideBytes, count, instanceCursor + first );
				if ( hasSyncIDs )
					syncIDs.uploadBytes( ed.syncIDs, first * 4, count, instanceCursor + first );
			}
			ed.uploadCursor = instanceCursor;
			ed.uploadedCount = ed.instanceCount;
			instanceCursor += ed.instanceCount;
		}
	}

	public function syncGPU(ctx : h3d.scene.RenderContext) {
		uploadInstances();
		var s = batcher.syncShader;
		s.instancesData = instancesData;
		s.instanceStride = batchShader.paramsSize;
		s.modelViewOffset = modelViewPos >> 2;
		s.instanceCount = totalInstanceCount;
		s.syncIDs = syncIDs;
		ctx.computeDispatch(cast s, hxd.Math.ceil(totalInstanceCount/64.0), false);
	}

	function getTextureHandlePos( fb : StreamingFeedback ) {
		if( textureHandlePos.length == 0 || textureHandles == null )
			return null;
		if ( textureHandlePosBuffer == null ) {
			var bytes = haxe.io.Bytes.alloc(textureHandlePos.length << 2);
			for ( i in 0...textureHandlePos.length )
				bytes.setInt32(i << 2, textureHandlePos[i]);
			textureHandlePosBuffer = new h3d.Buffer(textureHandlePos.length, hxd.BufferFormat.INDEX32, [UniformBuffer]);
			textureHandlePosBuffer.uploadBytes(bytes, 0, textureHandlePos.length);
		}
		fb.track(textureHandles);
		return textureHandlePosBuffer;
	}

	public function draw( ctx : h3d.scene.RenderContext, formats : hxd.BufferFormat.MultiFormat, buffers : Array<h3d.Buffer> ) {
		if( viewCommandCount < 0 )
			return;
		var fb = ctx.streamingFeedback;
		if ( textureHandles != null )
			ctx.selectTextureHandles( textureHandles, fb == null || !fb.isActive() );
		if ( bufferHandles != null )
			ctx.selectBufferHandles( bufferHandles );
		var engine = ctx.engine;
		@:privateAccess engine.driver.selectMultiBuffers(formats, buffers);
		var slot = batcher.getViewSlot(ctx.currentView, viewStart, viewCount);
		var command = batcher.command;
		@:privateAccess {
			command.data = batcher.commands.vbuf;
			command.countBuffer = batcher.counts.vbuf;
			command.commandCount = viewCommandCount;
			command.offset = commandOffset + slot * viewCommandCount;
			command.countOffset = countOffset + slot;
		}
		engine.renderInstanced(primitive.indexes, command);
	}

	public function dispose() {
		var alloc = hxd.impl.Allocator.get();
		if ( instancesData != null ) {
			alloc.disposeBuffer(instancesData);
			instancesData = null;
		}
		if ( instancesInfos != null ) {
			alloc.disposeBuffer(instancesInfos);
			instancesInfos = null;
		}
		if( syncIDs != null ) {
			alloc.disposeBuffer(syncIDs);
			syncIDs = null;
		}
		viewCommandCount = -1;
		textureHandlePosBuffer?.dispose();
		textureHandlePosBuffer = null;
	}
}

@:allow(h3d.scene.BatchPass)
private class EmitData {
	public var instanceCount(default, null) : Int;
	var instancesInfos : haxe.io.Bytes;
	var instancesData : hxd.FloatBuffer;
	var syncIDs : haxe.io.Bytes;
	var batchPass : BatchPass;
	var bufferHandles : Array<h3d.BufferHandle> = [];
	var textureHandles : Array<h3d.mat.TextureHandle> = [];
	var capacity : Int = 0;
	var uploadCursor = -1;
	var uploadedCount = 0;

	public function new(bp : BatchPass) {
		batchPass = bp;
		bp.toEmit.push(this);
	};

	function growBytes( b : haxe.io.Bytes, count : Int, stride : Int ) {
		if ( b == null )
			return haxe.io.Bytes.alloc(hxd.Math.imax(count, capacity) * stride);
		var minSize = count * stride;
		if ( b.length >= minSize )
			return b;
		var n = haxe.io.Bytes.alloc( hxd.Math.imax((b.length >> 1) * 3, minSize) );
		n.blit(0, b, 0, b.length);
		return n;
	}

	public inline function reserve( count : Int ) {
		capacity += count;
	}

	public function emitInstance( subMeshID : Int, subPartID : Int, shaderData : ShaderData, worldPosition : h3d.Matrix, syncID : Int ) {
		if ( shaderData.bufferHandles != null)
			for ( b in shaderData.bufferHandles )
				if ( bufferHandles.indexOf(b) < 0 )
					bufferHandles.push(b);
		if ( shaderData.textureHandles != null)
			for ( t in shaderData.textureHandles )
				if ( textureHandles.indexOf(t) < 0 )
					textureHandles.push(t);
		batchPass.instancesDirty = true;
		batchPass.totalInstanceCount++;
		var instanceID = instanceCount++;

		if ( subPartID > 0xFFFF || subMeshID > 0xFFFF )
			throw 'ID overflow. Too many models';

		var instanceInfosStride = BatchPass.PASS_INSTANCES_INFOS_FMT.strideBytes;
		instancesInfos = growBytes(instancesInfos, instanceCount, instanceInfosStride);
		instancesInfos.setInt32(instanceID * instanceInfosStride, subMeshID << 16 | subPartID );

		if ( batchPass.hasSyncIDs ) {
			syncIDs = growBytes(syncIDs, instanceCount, 4);
			syncIDs.setInt32(instanceID << 2, syncID);
		}

		var instanceDataStride = batchPass.batchShader.paramsSize * 4;
		var minInstanceDataSize = instanceCount * instanceDataStride;
		if ( instancesData == null )
			instancesData = new hxd.FloatBuffer(hxd.Math.imax(instanceCount, capacity) * instanceDataStride);
		if ( instancesData.length < minInstanceDataSize)
			instancesData.grow((minInstanceDataSize >> 1) * 3);

		var instanceDataStart = instanceID * instanceDataStride;
		#if hl
		var instanceByteStride = instanceDataStride * 4;
		var instanceByteStart = instanceID * instanceByteStride;
		var dst = hl.Bytes.getArray(instancesData.getNative());
		var src = hl.Bytes.getArray(shaderData.data.getNative());
		dst.blit(instanceByteStart, src, 0, instanceByteStride);
		#else
		var data = shaderData.data;
		for ( i in 0...instanceDataStride )
			instancesData[instanceDataStart + i] = data[i];
		#end

		var bp = batchPass;
		if ( bp.modelViewPos >= 0 )
			new hxd.FloatBufferLoader(instancesData, instanceDataStart + bp.modelViewPos).loadMatrix(worldPosition);
		if ( bp.previousModelViewPos >= 0 )
			new hxd.FloatBufferLoader(instancesData, instanceDataStart + bp.previousModelViewPos).loadMatrix(worldPosition);
		if ( bp.modelViewInversePos >= 0 )
			new hxd.FloatBufferLoader(instancesData, instanceDataStart + bp.modelViewInversePos).loadMatrix(worldPosition.getInverse());
	}

	public function dispose() {
		batchPass.instancesDirty = true;
		if ( batchPass.totalInstanceCount < instanceCount )
			throw "assert";
		batchPass.totalInstanceCount -= instanceCount;
		batchPass.toEmit.remove(this);
		batchPass = null;
		instancesData = null;
		instancesInfos = null;
		instanceCount = 0;
		capacity = 0;
	}
}
