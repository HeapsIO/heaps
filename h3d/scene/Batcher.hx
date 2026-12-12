package h3d.scene;

/** Batcher API **/

enum BatcherFlags {
	ManualEmitGPU;
}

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
	static final BATCH_START_FMT = hxd.BufferFormat.make([{ name : "Batch_Start", type : DFloat }]);
	var primitives : Array<h3d.prim.BatchPrimitive> = [];
	var instancesOffset : h3d.Buffer;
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
		instancesOffset?.dispose();
	}

	public function checkOffsetBuffer( instanceCount : Int ) {
		if ( instancesOffset == null || instancesOffset.vertices < instanceCount || instancesOffset.isDisposed() ) {
			if ( instancesOffset != null ) {
				instancesOffset.dispose();
				for ( p in primitives )
					p.removeBuffer(instancesOffset);
			}
			var tmp = haxe.io.Bytes.alloc(4 * instanceCount);
			for ( i in 0...instanceCount )
				tmp.setFloat(i<<2, i);
			instancesOffset = new h3d.Buffer(instanceCount, BATCH_START_FMT);
			instancesOffset.uploadBytes(tmp, 0, instanceCount);
			for ( p in primitives )
				p.addBuffer(instancesOffset);
		}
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
	public var shadowMaxDistance = -1.0;
	public var shadowCameraFrustumCulling = false; // Aggressive culling inside Shadow passes, using player camera frustum
	public var hzbCulling = false;
	public var isRelative : Bool = false;
	public var batchFlags = new haxe.EnumFlags<BatcherFlags>();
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
	var cullEvent : String;

	static inline var MAX_SHADOW_CASCADES = 4;
	var cascadeMap : h3d.pass.CascadeShadowMap;
	var cascadeFrame = -1;
	var cascadeCount = 0;
	var cascadeView = new h3d.Matrix();
	var cascadeMin = [for( i in 0...MAX_SHADOW_CASCADES ) new h3d.Vector4()];
	var cascadeMax = [for( i in 0...MAX_SHADOW_CASCADES ) new h3d.Vector4()];
	var cascadeBounds = new h3d.col.Bounds();

	function prepareCascades( ctx : h3d.scene.RenderContext ) : Int {
		if ( cascadeFrame == ctx.frame )
			return cascadeCount;
		cascadeFrame = ctx.frame;
		cascadeCount = 0;
		cascadeMap = null;
		var light = Std.downcast(ctx.lightSystem?.shadowLight, h3d.scene.pbr.Light);
		if ( light == null || !light.allocated )
			return 0;
		var csm = Std.downcast(light.shadows, h3d.pass.CascadeShadowMap);
		if ( csm == null || !csm.enabled || csm.mode == h3d.pass.Shadows.RenderMode.None || csm.cascade > MAX_SHADOW_CASCADES )
			return 0;
		csm.prepareCulling(ctx);
		cascadeMap = csm;
		cascadeCount = csm.cascade;
		cascadeView.load(csm.getCullingView());
		for ( i in 0...cascadeCount ) {
			var minSize = csm.getCasterBounds(i, cascadeBounds);
			cascadeMin[i].set(cascadeBounds.xMin, cascadeBounds.yMin, cascadeBounds.zMin, minSize);
			cascadeMax[i].set(cascadeBounds.xMax, cascadeBounds.yMax, cascadeBounds.zMax, 0.0);
		}
		return cascadeCount;
	}

	function getShadowSlot( ctx : h3d.scene.RenderContext, cascades : Int ) : Int {
		var view = ctx.currentView;
		if ( view.idx > cascades || cascadeMap == null || !cascadeMap.isCascadeView(view) )
			return 0;
		return view.idx;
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

	public function new( parent : h3d.scene.Object, renderer : h3d.scene.Renderer, library : BatchLibrary = null, batchFlags = null ) {
		if ( !h3d.Engine.getCurrent().driver.hasFeature(Bindless) )
			throw "h3d.scene.Batcher requires Bindless support.";
		super(parent);
		if ( batchFlags != null )
			this.batchFlags = batchFlags;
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

				var subMeshID = batch.addModel(m);
				var materialStart = materials.length;
				var meshMaterials = m.getMeshMaterials();
				for ( mat in meshMaterials )
					materials.push(batch.addMaterial(mat, draws, renderer));

				var meshInstance = new MeshInstance(m.getAbsPos() * invPos, batchID, subMeshID, materialStart, meshMaterials.length);
				meshes.push(meshInstance);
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

	public function syncGPU(ctx : h3d.scene.RenderContext) {
		if ( !batchFlags.has(ManualEmitGPU) )
			throw "Can't call syncGPU without flag ManualEmitGPU";
		for ( b in batches )
			b.syncGPU(ctx);
		ctx.memoryBarrier();
	}

	public function emitGPU(ctx : h3d.scene.RenderContext) {
		if ( !batchFlags.has(ManualEmitGPU) )
			throw "Can't call emitGPU without flag ManualEmitGPU";
		beginCullEvent(ctx);
		for ( b in batches )
			b.emitGPU(ctx);
		ctx.memoryBarrier();
		ctx.engine.driver.endEvent();
	}

	function beginCullEvent( ctx : h3d.scene.RenderContext ) {
		if ( cullEvent == null )
			cullEvent = "Cull " + (name ?? "Batcher");
		ctx.engine.driver.beginEvent(cullEvent);
	}

	override function emit( ctx : h3d.scene.RenderContext ) {
		var maxInstanceCount = 0;
		for ( b in batches ) {
			b.uploadPrimitive(ctx);
			if ( b.totalInstanceCount == 0 )
				continue;
			maxInstanceCount = hxd.Math.imax(b.totalInstanceCount, maxInstanceCount);
		}

		if ( maxInstanceCount == 0 )
			return;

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

		var doDispatch = !batchFlags.has(ManualEmitGPU);
		if ( doDispatch )
			beginCullEvent(ctx);
		for ( batchID => b in batches )
			b.emit(ctx, batchID, doDispatch);

		if ( doDispatch ) {
			ctx.memoryBarrier();
			ctx.engine.driver.endEvent();
		}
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
		if ( primitive.gpuSubMeshInfos == null || primitive.gpuSubMeshInfos.isDisposed() ) {
			primitive.alloc(ctx.engine);
			if ( batcher.library.instancesOffset != null )
				primitive.addBuffer(batcher.library.instancesOffset);
		}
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

	public function emitGPU(ctx : h3d.scene.RenderContext) {
		for ( i => p in passes ) {
			if ( p.totalInstanceCount == 0 )
				continue;
			p.emitGPU(ctx);
		}
	}

	public function emit( ctx : h3d.scene.RenderContext, batchID : Int, doEmitGPU : Bool ) {
		if ( totalInstanceCount == 0 )
			return;

		for ( i => p in passes ) {
			if ( p.totalInstanceCount == 0 )
				continue;
			if ( doEmitGPU )
				p.emitGPU(ctx);
			ctx.emitPass(p.pass, batcher).index = i << 16 | batchID;
			batcher.library.checkOffsetBuffer(p.totalInstanceCount);
		}
	}

	public function draw( ctx : h3d.scene.RenderContext ) {
		passes[ctx.drawPass.index >> 16].draw(ctx);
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
		@const var ENABLE_FRUSTUM_CULLING : Bool;
		@const var ENABLE_DISTANCE_CLIPPING : Bool;
		@const var ENABLE_HZB_CULLING : Bool;

		@global var camera : {
			var position : Vec3;
			var proj : Mat4;
			var view : Mat4;
			var zNear : Float;
			var zFar : Float;
		}

		@param var instancesData : StorageBuffer<Vec4>;
		@param var instanceStride : Int;
		@param var modelViewOffset : Int;
		@param var instancesInfos : StorageBuffer<Int>; // 1 elements => 0 : flags = subPartID(16 bits) + subMeshID(16 bits)
		@param var subMeshInfos : StorageBuffer<Vec4>; // 2 elements => 0 : xyz : bounds center, w : lodStart, 1 : xyz : bounds half extents (bounding sphere radius = length), w : lodCount
		@param var lodInfos : StorageBuffer<Float>; // x : screenRatio
		@param var subPartInfos : StorageBuffer<Int>; // 2 elements => 0 : indexCount, 1 : indexStart
		@param var countBuffer : RWBuffer<Int>;
		@param var commandBuffer : RWBuffer<Int>;
		@param var instanceCount : Int;

		@const var IS_RELATIVE : Bool;
		@param var worldMatrix : Mat4;

		@param var frustum : Buffer<Vec4, 6>;

		@param var maxDistance : Float = -1;
		@param var meshLodScale : Float = 1.0;

		final subMeshInfosStride : Int = 2;
		final subPartInfosStride : Int = 2;

		final MAX_CASCADES : Int = 4;
		@param var cascadeCount : Int;
		@param var cascadeView : Mat4;
		@param var cascadeMin : Array<Vec4, MAX_CASCADES>;
		@param var cascadeMax : Array<Vec4, MAX_CASCADES>;
		@param var commandCapacity : Int;

		@param var hzb : Sampler2D;
		@param var hzbSize : Vec2;

		@const var ENABLE_STREAMING_FEEDBACK : Bool;
		@param var streamingFeedback : RWBuffer<Int>;
		@param var feedbackSize : Int;
		@param var textureHandlePos : StorageBuffer<Int>;
		@param var textureHandleCount : Int;

		function writeStreamingFeedback( instanceID : Int ) {
			var base = instanceID * instanceStride;
			for ( i in 0...textureHandleCount ) {
				var pos = textureHandlePos[i];
				var v = instancesData[base + (pos >> 2)];
				var c = pos & 3;
				var f = c == 0 ? v.x : (c == 1 ? v.y : (c == 2 ? v.z : v.w));
				var srv = floatBitsToInt(f);
				if ( srv < feedbackSize && streamingFeedback[srv] == 0 )
					streamingFeedback[srv] = 1;
			}
		}

		function insideOBB(pos : Vec3, extents : Vec3, min : Vec3, max : Vec3) : Bool {
			return (pos.x + extents.x) > min.x && (pos.x - extents.x) < max.x &&
					(pos.y + extents.y) > min.y && (pos.y - extents.y) < max.y &&
					(pos.z + extents.z) > min.z && (pos.z - extents.z) < max.z;
		}

		function emitInstance(instanceID : Int, indexCount : Int, instanceCount : Int, startIndex : Int, startVertex : Int, baseInstance : Int ) {
			var instancePos = instanceID * 5;
			commandBuffer[instancePos + 0] = indexCount;
			commandBuffer[instancePos + 1] = instanceCount;
			commandBuffer[instancePos + 2] = startIndex;
			commandBuffer[instancePos + 3] = startVertex;
			commandBuffer[instancePos + 4] = baseInstance;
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

		function main() {
			setLayout(64, 1, 1);
			var instanceID = computeVar.workGroup.x * 64 + computeVar.localInvocationIndex;
			if ( instanceID >= instanceCount )
				return;

			var modelViewPos = instanceID * instanceStride + modelViewOffset;
			var modelView = mat4(
				instancesData[modelViewPos + 0],
				instancesData[modelViewPos + 1],
				instancesData[modelViewPos + 2],
				instancesData[modelViewPos + 3],
			);
			var scale = vec3(
				length(vec3(modelView[0].x,modelView[1].x,modelView[2].x)),
				length(vec3(modelView[0].y,modelView[1].y,modelView[2].y)),
				length(vec3(modelView[0].z,modelView[1].z,modelView[2].z))
			);

			if ( dot(scale, scale) < 1e-12 )
				return;

			var flags : Int = instancesInfos[instanceID];
			var subMeshID : Int = flags >> 16;

			var subMeshPos = subMeshID * subMeshInfosStride;
			var bbCenter = subMeshInfos[subMeshPos + 0].xyz;
			var lodStart : Int = floatBitsToInt(subMeshInfos[subMeshPos + 0].w);
			var bbHalfExtents = subMeshInfos[subMeshPos + 1].xyz;
			var lodCount : Int = floatBitsToInt(subMeshInfos[subMeshPos + 1].w);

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

			if ( ENABLE_FRUSTUM_CULLING ) {
				@unroll for ( i  in 0...6 ) {
					var plane = frustum[i];
					var extent = abs(dot(plane.xyz, boxAxes[0])) + abs(dot(plane.xyz, boxAxes[1])) + abs(dot(plane.xyz, boxAxes[2]));
				 	if ((dot(plane.xyz, position) - plane.w) < -extent)
						return;
				}
			}

			if ( ENABLE_HZB_CULLING ) {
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
						return;
				}
			}

			var toCam = camera.position - position.xyz;
			var distToCam = length(toCam);
			if ( ENABLE_DISTANCE_CLIPPING )
				if ( distToCam > maxDistance )
					return;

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

			var subPartID : Int = flags & 0xFFFF;
			var subPartPos = (subPartID + lodSelected) * subPartInfosStride;
			var indexCount : Int = subPartInfos[subPartPos + 0];
			var indexStart : Int = subPartInfos[subPartPos + 1];

			if ( cascadeCount > 0 ) {
				var posLs = position * cascadeView.mat3x4();
				var lightRot = cascadeView.mat3();
				var extentsLs = abs(boxAxes[0] * lightRot) + abs(boxAxes[1] * lightRot) + abs(boxAxes[2] * lightRot);
				var dimension = 2.0 * max(extentsLs.x, max(extentsLs.y, extentsLs.z));
				var inCascade = false;
				@unroll for ( c in 0...MAX_CASCADES ) {
					var cMin = cascadeMin[c];
					var cMax = cascadeMax[c];
					if ( c < cascadeCount && dimension >= cMin.w && insideOBB(posLs, extentsLs, cMin.xyz, cMax.xyz) ) {
						var cascadeID = atomicAdd( countBuffer, c + 1, 1 );
						emitInstance( (c + 1) * commandCapacity + cascadeID, indexCount, 1, indexStart, 0, instanceID );
						inCascade = true;
					}
				}
				if ( ENABLE_STREAMING_FEEDBACK && inCascade )
					writeStreamingFeedback(instanceID);
			} else if ( ENABLE_STREAMING_FEEDBACK )
				writeStreamingFeedback(instanceID);

			var id = atomicAdd( countBuffer, 0, 1 );
			emitInstance( id, indexCount, 1, indexStart, 0, instanceID );
		}
	}
}

@:allow(h3d.scene.EmitData)
private class BatchPass {
	static var shaderPerInstCache : Map<Int, Array<String>> = [];

	static final INDIRECT_DRAW_ARGUMENTS_FMT = hxd.BufferFormat.make([{ name : "", type : DVec4 }, { name : "", type : DFloat }]);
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
	var modelViewOffset : Int;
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

	var command : h3d.impl.InstanceBuffer;
	var commandBuffer : h3d.Buffer;
	var commandCapacity = 0;
	var commandSlots = 0;
	var emittedCascades = 0;
	var countBuffer : h3d.GPUCounter;
	var builderShader = new BatchCommandBuilder();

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
				if ( g.gid == modelViewID ) {
					modelViewOffset = p.pos >> 2;
					modelViewPos = p.pos;
				} else if ( g.gid == modelViewInverseID )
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

	function checkCommandBuffer( slots : Int ) {
		if ( commandBuffer != null && commandCapacity >= totalInstanceCount && commandSlots >= slots )
			return;
		var alloc = hxd.impl.Allocator.get();
		if ( commandBuffer != null )
			alloc.disposeBuffer(commandBuffer);
		var prevSlots = commandSlots;
		commandCapacity = hxd.Math.imax(commandCapacity, hxd.impl.Allocator.roundPOT(totalInstanceCount));
		commandSlots = hxd.Math.imax(commandSlots, slots);
		commandBuffer = alloc.allocBuffer( commandCapacity * commandSlots, INDIRECT_DRAW_ARGUMENTS_FMT, UniformReadWrite );
		if ( command == null )
			command = new h3d.impl.InstanceBuffer();
		@:privateAccess command.data = commandBuffer.vbuf;
		if ( countBuffer == null || prevSlots != commandSlots ) {
			countBuffer?.dispose();
			countBuffer = new GPUCounter(commandSlots);
			@:privateAccess command.countBuffer = countBuffer.buffer.vbuf;
		}
	}

	public function syncGPU(ctx : h3d.scene.RenderContext) {
		uploadInstances();
		var s = batcher.syncShader;
		s.instancesData = instancesData;
		s.instanceStride = batchShader.paramsSize;
		s.modelViewOffset = modelViewOffset;
		s.instanceCount = totalInstanceCount;
		s.syncIDs = syncIDs;
		ctx.computeDispatch(cast s, hxd.Math.ceil(totalInstanceCount/64.0), false);
	}

	public function emitGPU(ctx : h3d.scene.RenderContext) {
		uploadInstances();
		var cascades = isShadowPass ? batcher.prepareCascades(ctx) : 0;
		checkCommandBuffer(cascades + 1);
		emittedCascades = cascades;
		builderShader.instancesData = instancesData;
		builderShader.instanceStride = batchShader.paramsSize;
		builderShader.modelViewOffset = modelViewOffset;
		builderShader.instancesInfos = instancesInfos;
		builderShader.subMeshInfos = primitive.gpuSubMeshInfos;
		builderShader.lodInfos = primitive.gpuLodInfos;
		builderShader.subPartInfos = primitive.gpuSubPartInfos;
		builderShader.instanceCount = totalInstanceCount;
		builderShader.commandBuffer = commandBuffer;
		builderShader.countBuffer = countBuffer.buffer;
		builderShader.commandCapacity = commandCapacity;
		builderShader.IS_RELATIVE = batcher.isRelative;
		builderShader.worldMatrix = batcher.getAbsPos();

		builderShader.frustum = ctx.getCameraFrustumBuffer();

		builderShader.cascadeCount = cascades;
		builderShader.cascadeView = batcher.cascadeView;
		builderShader.cascadeMin = batcher.cascadeMin;
		builderShader.cascadeMax = batcher.cascadeMax;

		if ( isShadowPass ) {
			builderShader.ENABLE_FRUSTUM_CULLING = batcher.shadowCameraFrustumCulling;
			builderShader.ENABLE_HZB_CULLING = false;
			builderShader.ENABLE_DISTANCE_CLIPPING = batcher.shadowMaxDistance > 0.0;
			builderShader.maxDistance = batcher.shadowMaxDistance;
		} else {
			builderShader.ENABLE_FRUSTUM_CULLING = true;
			builderShader.ENABLE_DISTANCE_CLIPPING = false;
			if ( batcher.hzbCulling ) {
				builderShader.ENABLE_HZB_CULLING = true;
				builderShader.hzb = ctx.hzb;
				builderShader.hzbSize.set(ctx.hzb.width, ctx.hzb.height);
			} else {
				builderShader.ENABLE_HZB_CULLING = false;
			}
		}

		builderShader.meshLodScale = ctx.meshLodScale;
		setupStreamingFeedback(ctx);
		countBuffer.reset();
		ctx.computeDispatch(builderShader, hxd.Math.ceil(totalInstanceCount/64.0), false);
	}

	function setupStreamingFeedback( ctx : h3d.scene.RenderContext ) {
		var fb = textureHandlePos.length > 0 && textureHandles != null ? ctx.getStreamingFeedback() : null;
		if ( fb == null || !fb.isActive() ) {
			builderShader.ENABLE_STREAMING_FEEDBACK = false;
			return;
		}
		if ( textureHandlePosBuffer == null ) {
			var bytes = haxe.io.Bytes.alloc(textureHandlePos.length << 2);
			for ( i in 0...textureHandlePos.length )
				bytes.setInt32(i << 2, textureHandlePos[i]);
			textureHandlePosBuffer = new h3d.Buffer(textureHandlePos.length, hxd.BufferFormat.INDEX32, [UniformBuffer]);
			textureHandlePosBuffer.uploadBytes(bytes, 0, textureHandlePos.length);
		}
		builderShader.ENABLE_STREAMING_FEEDBACK = true;
		builderShader.streamingFeedback = fb.getBuffer();
		builderShader.feedbackSize = fb.getSize();
		builderShader.textureHandlePos = textureHandlePosBuffer;
		builderShader.textureHandleCount = textureHandlePos.length;
		fb.track(textureHandles);
	}

	public function draw( ctx : h3d.scene.RenderContext ) {
		var fb = ctx.streamingFeedback;
		if ( textureHandles != null )
			ctx.selectTextureHandles( textureHandles, fb == null || !fb.isActive() );
		if ( bufferHandles != null )
			ctx.selectBufferHandles( bufferHandles );
		var engine = ctx.engine;
		@:privateAccess engine.driver.selectMultiBuffers(primitive.formats, primitive.buffers);
		var slot = isShadowPass ? batcher.getShadowSlot(ctx, emittedCascades) : 0;
		@:privateAccess {
			command.commandCount = totalInstanceCount;
			command.offset = slot * commandCapacity;
			command.countOffset = slot;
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
		if ( commandBuffer != null ) {
			alloc.disposeBuffer(commandBuffer);
			commandBuffer = null;
		}
		commandCapacity = 0;
		commandSlots = 0;
		emittedCascades = 0;
		if( syncIDs != null ) {
			alloc.disposeBuffer(syncIDs);
			syncIDs = null;
		}
		countBuffer?.dispose();
		countBuffer = null;
		textureHandlePosBuffer?.dispose();
		textureHandlePosBuffer = null;
		command = null;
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
