package h3d.scene.pbr;

class VolumetricSceneSphere {

	public var x : Float;
	public var y : Float;
	public var z : Float;
	public var radius : Float;

	public function new( x = 0., y = 0., z = 0., radius = 1. ) {
		this.x = x;
		this.y = y;
		this.z = z;
		this.radius = radius;
	}
}

class VolumetricSceneGroup {

	public var spheres : Array<VolumetricSceneSphere> = [];
	public var bounds = new h3d.col.Bounds();
	public var first = 0;
	public var texture : h3d.mat.Texture3D;
	public var lightTexture : h3d.mat.Texture3D;

	public function new() {
	}
}

class VolumetricSceneBuild extends hxsl.Shader {

	static var SRC = {

		@param var output : RWTexture3D<Float>;
		@param var spheres : StorageBuffer<Vec4>;
		@param var first : Int;
		@param var count : Int;
		@param var boxMin : Vec3;
		@param var cellSize : Float;
		@param var k : Float;

		function smin( a : Float, b : Float ) : Float {
			var h = max(k - abs(a - b), 0.0) / k;
			return min(a, b) - h * h * k * 0.25;
		}

		function main() {
			setLayout(4, 4, 4);
			var cell = ivec3(computeVar.globalInvocation);
			var size = ivec3(output.size());
			if( cell.x >= size.x || cell.y >= size.y || cell.z >= size.z )
				return;
			var p = boxMin + (vec3(cell) + 0.5) * cellSize;
			var d = 1e10;
			for( i in 0...count ) {
				var s = spheres[first + i];
				d = smin(d, length(p - s.xyz) - s.w);
			}
			output.store(cell, d);
		}
	}
}

class VolumetricSceneLighting extends h3d.shader.pbr.DefaultForward.DefaultForwardBase {

	static var SRC = {

		@param var lightVolume : RWTexture3D<Vec4>;
		@param var boxMin : Vec3;
		@param var cellSize : Float;

		function directLighting( lightColor : Vec3, lightDirection : Vec3, specularDirection : Vec3 ) : Vec3 {
			return lightColor;
		}

		function main() {
			setLayout(4, 4, 4);
			var cell = ivec3(computeVar.globalInvocation);
			var size = ivec3(lightVolume.size());
			if( cell.x >= size.x || cell.y >= size.y || cell.z >= size.z )
				return;
			transformedPosition = boxMin + (vec3(cell) + 0.5) * cellSize;
			transformedNormal = vec3(0.0, 0.0, 1.0);
			view = vec3(0.0, 0.0, 1.0);
			albedoGamma = vec3(0.0);
			pbrSpecularColor = vec3(0.0);
			pixelColor = vec4(0.0);
			metalness = 0.0;
			emissive = 0.0;
			lightVolume.store(cell, vec4(evaluateLighting(), 1.0));
		}
	}
}

class VolumetricSceneShader extends hxsl.Shader {

	static var SRC = {

		final MAX_STEPS : Int = 256;

		@global var camera : {
			var position : Vec3;
			var viewProj : Mat4;
			var inverseViewProj : Mat4;
			var projFlip : Float;
		};

		@global var global : {
			var frame : Int;
		};

		@input var input : {
			var position : Vec3;
		};

		var output : {
			var position : Vec4;
			var color : Vec4;
		};

		@param var boxMin : Vec3;
		@param var boxMax : Vec3;
		@param var sdfVoxels : Sampler3D;
		@param var lightVoxels : Sampler3D;
		@param var depthMap : Sampler2D;
		@param var minStep : Float;
		@param var density : Float;
		@param var color : Vec3;

		var worldPos : Vec3;
		var projPos : Vec4;

		function boxEntry( origin : Vec3, dir : Vec3 ) : Float {
			var invDir = 1.0 / dir;
			var tNear = min((boxMin - origin) * invDir, (boxMax - origin) * invDir);
			return max(max(tNear.x, tNear.y), max(tNear.z, 0.0));
		}

		function getDepthPos() : Vec3 {
			var screenPos = projPos.xy / projPos.w;
			var depth = depthMap.getLod(screenToUv(screenPos), 0).r;
			var pos = vec4(screenPos, depth, 1) * camera.inverseViewProj;
			return pos.xyz / pos.w;
		}

		function sampleSdf( pos : Vec3 ) : Float {
			var uvw = (pos - boxMin) / (boxMax - boxMin);
			return sdfVoxels.getLod(uvw, 0).r;
		}

		function sampleLight( pos : Vec3 ) : Vec3 {
			var uvw = (pos - boxMin) / (boxMax - boxMin);
			return lightVoxels.getLod(uvw, 0).rgb;
		}

		function getJitter() : Float {
			var p = fragCoord.xy + 5.588238 * float(global.frame % 64);
			return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715))));
		}

		function getDensity( pos : Vec3, sdf : Float ) : Float {
			return density;
		}

		function getLighting( pos : Vec3, dir : Vec3, sdf : Float, sampleDensity : Float ) : Vec3 {
			return color;
		}

		function vertex() {
			worldPos = mix(boxMin, boxMax, input.position + 0.5);
			projPos = vec4(worldPos, 1) * camera.viewProj;
			output.position = projPos * vec4(1, camera.projFlip, 1, 1);
		}

		function fragment() {
			var origin = camera.position;
			var dir = normalize(worldPos - origin);
			var tEntry = boxEntry(origin, dir);
			var tExit = min(distance(worldPos, origin), distance(getDepthPos(), origin));
			if( tEntry >= tExit )
				discard;

			var t = tEntry;
			var jitter = getJitter();
			var stepScale = jitter;
			var transmittance = 1.0;
			var rgb = vec3(0.0);
			var steps = 0;
			while( t < tExit && transmittance > 0.01 && steps < MAX_STEPS ) {
				var pos = origin + dir * t;
				var d = sampleSdf(pos);
				var stepSize = max(d, minStep);
				if( d < 0.0 ) {
					stepSize *= stepScale;
					stepScale = 1.0;
				} else
					stepScale = jitter;
				stepSize = min(stepSize, tExit - t);
				if( d < 0.0 ) {
					var sampleDensity = getDensity(pos, d);
					var stepTransmittance = exp(-sampleDensity * stepSize);
					rgb += transmittance * (1.0 - stepTransmittance) * getLighting(pos, dir, d, sampleDensity);
					transmittance *= stepTransmittance;
				}
				t += stepSize;
				steps++;
			}

			output.color = vec4(rgb, 1.0 - transmittance);
		}
	}
}

class VolumetricSceneDebugShader extends VolumetricSceneShader {

	static var SRC = {

		final MAX_CELLS : Int = 2048;
		@param var emptyColor : Vec3 = vec3(1.0, 0.12, 0.08);
		@param var filledColor : Vec3 = vec3(0.15, 0.85, 0.2);
		@param var emptyAlpha : Float = 0.015;
		@param var insideAlpha : Float = 0.03;
		@param var shellAlpha : Float = 0.25;
		@param var gridAlpha : Float = 0.3;
		@param var gridWidth : Float = 0.03;

		function fragment() {
			var origin = camera.position;
			var dir = normalize(worldPos - origin);
			var pixelAngle = length(fwidth(dir));
			dir += step(abs(dir), vec3(1e-5)) * 2e-5;
			var tEntry = boxEntry(origin, dir);
			var tExit = min(distance(worldPos, origin), distance(getDepthPos(), origin));
			if( tEntry >= tExit )
				discard;

			var size = sdfVoxels.size();
			var toGrid = size / (boxMax - boxMin);
			var start = (origin + dir * tEntry - boxMin) * toGrid;
			var gridDir = dir * toGrid;
			var cellDir = sign(gridDir);
			var tDelta = abs(1.0 / gridDir);
			var cell = clamp(floor(start), vec3(0.0), size - 1.0);
			var tMax = (cell + max(cellDir, vec3(0.0)) - start) / gridDir;

			var tNear = min((boxMin - origin) / dir, (boxMax - origin) / dir);
			var face = step(vec3(tEntry), tNear) * step(1e-4, tEntry);

			var t = 0.0;
			var tEnd = tExit - tEntry;
			var transmittance = 1.0;
			var rgb = vec3(0.0);
			var cellCount = 0.0;
			var inside = tEntry <= 0.0 && sdfVoxels.fetch(ivec3(cell)).r < 0.0;
			var steps = 0;
			while( t < tEnd && transmittance > 0.01 && steps < MAX_CELLS ) {
				var onFace = min(dot(face, vec3(1.0)), 1.0);
				var pixel = (t + tEntry) * pixelAngle * toGrid.x;
				var border = 0.5 - abs(fract(start + gridDir * t) - 0.5) + face;
				var edge = min(border.x, min(border.y, border.z));
				var grid = 1.0 - smoothstep(gridWidth, gridWidth + pixel, edge);
				grid *= onFace * (1.0 - smoothstep(0.1, 0.3, pixel));
				var shade = mix(1.0, dot(face, vec3(0.65, 0.8, 1.0)) / max(dot(face, vec3(1.0)), 1.0), onFace);

				var gridFade = gridAlpha * grid * exp(-0.35 * cellCount);
				var filled = sdfVoxels.fetch(ivec3(cell)).r < 0.0;
				if( inside && !filled ) {
					var alpha = shellAlpha * (1.0 + grid);
					rgb += filledColor * shade * alpha * transmittance;
					transmittance *= 1.0 - alpha;
					inside = false;
				}
				if( filled && !inside ) {
					rgb += filledColor * shade * (1.0 - 0.6 * grid) * transmittance;
					transmittance = 0.0;
				} else {
					var alpha = (inside ? insideAlpha : emptyAlpha) + gridFade;
					rgb += (inside ? filledColor : emptyColor) * shade * alpha * transmittance;
					transmittance *= 1.0 - alpha;
					cellCount += 1.0;
				}

				t = min(tMax.x, min(tMax.y, tMax.z));
				face = step(tMax, vec3(t));
				tMax += face * tDelta;
				cell += face * cellDir;
				if( min(cell.x, min(cell.y, cell.z)) < 0.0 || max(cell.x - size.x, max(cell.y - size.y, cell.z - size.z)) >= 0.0 )
					break;
				steps++;
			}

			output.color = vec4(rgb, 1.0 - transmittance);
		}
	}
}

class VolumetricScene {

	public var spheres : Array<VolumetricSceneSphere> = [];
	public var groups : Array<VolumetricSceneGroup> = [];
	public var k : Float;
	public var cellSize : Float;
	public var minStep : Float;
	public var density : Float;
	public var color = new h3d.Vector();

	var buildShader = new VolumetricSceneBuild();
	var lightingShader = new VolumetricSceneLighting();
	var sphereBuffer : h3d.Buffer;
	var shader : VolumetricSceneShader;
	var pass : h3d.mat.Pass;
	var debugShader : VolumetricSceneDebugShader;
	var debugPass : h3d.mat.Pass;
	var output = new h3d.pass.OutputShader();
	var visible : Array<VolumetricSceneGroup> = [];

	public function new( ?shader : VolumetricSceneShader ) {
		this.shader = shader ?? new VolumetricSceneShader();
		pass = createPass("volumetricScene", this.shader);
	}

	function createPass( name : String, shader : VolumetricSceneShader ) {
		var pass = new h3d.mat.Pass(name, new hxsl.ShaderList(shader));
		pass.culling = Front;
		pass.depth(false, Always);
		pass.blend(One, OneMinusSrcAlpha);
		return pass;
	}

	public function render( ctx : h3d.scene.RenderContext, depthMap : h3d.mat.Texture ) {
		shader.minStep = minStep;
		shader.density = density;
		shader.color.load(color);
		drawGroups(ctx, depthMap, pass, shader);
	}

	public function updateLighting( ctx : h3d.scene.RenderContext ) {
		var lightBuffer = cast(ctx.scene.lightSystem, LightSystem).lightBuffer;
		lightBuffer.setBuffers(lightingShader);
		lightingShader.USE_INDIRECT = false;
		lightingShader.cellSize = cellSize;
		ctx.selectTextureHandles(lightBuffer.shadowHandles);
		for( g in groups ) {
			if( !ctx.camera.frustum.hasBounds(g.bounds) )
				continue;
			var t = g.lightTexture;
			lightingShader.lightVolume = t;
			lightingShader.boxMin.set(g.bounds.xMin, g.bounds.yMin, g.bounds.zMin);
			ctx.computeDispatch(lightingShader, Math.ceil(t.width / 4), Math.ceil(t.height / 4), Math.ceil(t.layerCount / 4));
		}
	}

	public function renderDebug( ctx : h3d.scene.RenderContext, depthMap : h3d.mat.Texture ) {
		if( debugPass == null ) {
			debugShader = new VolumetricSceneDebugShader();
			debugPass = createPass("volumetricSceneDebug", debugShader);
		}
		drawGroups(ctx, depthMap, debugPass, debugShader);
	}

	function drawGroups( ctx : h3d.scene.RenderContext, depthMap : h3d.mat.Texture, pass : h3d.mat.Pass, shader : VolumetricSceneShader ) {
		var cam = ctx.camera;
		visible.resize(0);
		for( g in groups )
			if( cam.frustum.hasBounds(g.bounds) )
				visible.push(g);
		if( visible.length == 0 )
			return;
		inline function dist2( g : VolumetricSceneGroup ) {
			var b = g.bounds;
			var dx = (b.xMin + b.xMax) * 0.5 - cam.pos.x;
			var dy = (b.yMin + b.yMax) * 0.5 - cam.pos.y;
			var dz = (b.zMin + b.zMax) * 0.5 - cam.pos.z;
			return dx * dx + dy * dy + dz * dz;
		}
		visible.sort((a, b) -> Reflect.compare(dist2(b), dist2(a)));

		var engine = ctx.engine;
		var shaders = @:privateAccess pass.shaders;
		var rts = output.compileShaders(ctx.globals, shaders);
		engine.selectMaterial(pass);
		engine.selectShader(rts);
		var buffers = ctx.shaderBuffers;
		buffers.grow(rts);
		ctx.fillGlobals(buffers, rts);
		engine.uploadShaderBuffers(buffers, Globals);
		var prim = h3d.prim.Cube.defaultUnitCube();
		shader.depthMap = depthMap;
		for( g in visible ) {
			var b = g.bounds;
			shader.boxMin.set(b.xMin, b.yMin, b.zMin);
			shader.boxMax.set(b.xMax, b.yMax, b.zMax);
			shader.sdfVoxels = g.texture;
			shader.lightVoxels = g.lightTexture;
			ctx.fillParams(buffers, rts, shaders);
			engine.uploadInstanceShaderBuffers(buffers);
			prim.render(engine);
		}
	}

	public function rebuild( ctx : h3d.scene.RenderContext ) {
		dispose();
		if( spheres.length == 0 || cellSize <= 0 )
			return;
		buildGroups();
		buildBounds();
		uploadSpheres();
		for( g in groups )
			buildTexture(ctx, g);
	}

	function buildGroups() {
		var n = spheres.length;
		var parent = [for( i in 0...n ) i];
		function find( i : Int ) {
			while( parent[i] != i ) {
				parent[i] = parent[parent[i]];
				i = parent[i];
			}
			return i;
		}
		for( i in 0...n ) {
			var a = spheres[i];
			for( j in i + 1...n ) {
				var b = spheres[j];
				var dx = a.x - b.x, dy = a.y - b.y, dz = a.z - b.z;
				var lim = a.radius + b.radius + k;
				if( dx * dx + dy * dy + dz * dz >= lim * lim )
					continue;
				var ra = find(i), rb = find(j);
				if( ra != rb )
					parent[rb] = ra;
			}
		}
		var byRoot = new Map<Int, VolumetricSceneGroup>();
		for( i in 0...n ) {
			var r = find(i);
			var g = byRoot.get(r);
			if( g == null ) {
				g = new VolumetricSceneGroup();
				byRoot.set(r, g);
				groups.push(g);
			}
			g.spheres.push(spheres[i]);
		}
	}

	function buildBounds() {
		var pad = k * 0.25 + cellSize;
		var first = 0;
		for( i in 0...groups.length ) {
			var g = groups[i];
			g.first = first;
			first += g.spheres.length;
			var b = g.bounds;
			b.empty();
			for( s in g.spheres )
				b.addSpherePos(s.x, s.y, s.z, s.radius + pad);
			b.xMin = Math.floor(b.xMin / cellSize) * cellSize;
			b.yMin = Math.floor(b.yMin / cellSize) * cellSize;
			b.zMin = Math.floor(b.zMin / cellSize) * cellSize;
			var w = hxd.Math.imax(Math.ceil(b.xSize / cellSize), 1);
			var h = hxd.Math.imax(Math.ceil(b.ySize / cellSize), 1);
			var d = hxd.Math.imax(Math.ceil(b.zSize / cellSize), 1);
			b.xMax = b.xMin + w * cellSize;
			b.yMax = b.yMin + h * cellSize;
			b.zMax = b.zMin + d * cellSize;
			g.texture = new h3d.mat.Texture3D(w, h, d, [Writable], R16F); // TODO proper allocation policy
			g.texture.setName("volumetricGroup" + i);
			g.lightTexture = new h3d.mat.Texture3D(w, h, d, [Writable], RG11B10UF);
			g.lightTexture.setName("volumetricGroupLight" + i);
		}
	}

	function uploadSpheres() {
		var n = spheres.length;
		var data = new hxd.FloatBuffer(n * 4);
		var p = 0;
		for( g in groups )
			for( s in g.spheres ) {
				data[p++] = s.x;
				data[p++] = s.y;
				data[p++] = s.z;
				data[p++] = s.radius;
			}
		sphereBuffer = new h3d.Buffer(n, hxd.BufferFormat.VEC4_DATA, [UniformBuffer]);
		sphereBuffer.uploadFloats(data, 0, n);
	}

	function buildTexture( ctx : h3d.scene.RenderContext, g : VolumetricSceneGroup ) {
		var t = g.texture;
		buildShader.output = t;
		buildShader.spheres = sphereBuffer;
		buildShader.first = g.first;
		buildShader.count = g.spheres.length;
		buildShader.boxMin.set(g.bounds.xMin, g.bounds.yMin, g.bounds.zMin);
		buildShader.cellSize = cellSize;
		buildShader.k = Math.max(k, 1e-4);
		ctx.computeDispatch(buildShader, Math.ceil(t.width / 4), Math.ceil(t.height / 4), Math.ceil(t.layerCount / 4));
	}

	public function getInfos() {
		var voxels = 0;
		for( g in groups )
			voxels += g.texture.width * g.texture.height * g.texture.layerCount;
		return '${groups.length} groups, ${spheres.length} spheres, $voxels voxels, ${Math.round(voxels * 6 / 1048576 * 10) / 10} MB';
	}

	public function dispose() {
		for( g in groups ) {
			g.texture.dispose();
			g.lightTexture.dispose();
		}
		groups = [];
		sphereBuffer?.dispose();
		sphereBuffer = null;
	}
}
