package hxd.tools;

typedef ConvexHullData = { vertices : Array<Float>, indexes : Array<Int> };
typedef LodAttribute = { offset : Int, size : Int, weight : Float, normalize : Bool };
typedef SimplifiedLod = { vertices : haxe.io.Bytes, materials : Array<haxe.io.Bytes>, error : Float };

/**
	The mesh processing of the FBX to HMD conversion : tangents, optimization and LODs, convex hulls.
	With the natives of HashLink in HL, the meshTools executable elsewhere (tools/meshTools, in the PATH).
	A platform that has these natives otherwise (a Node addon in Electron) replaces these functions.
**/
class MeshTools {

	static inline var LOD_MAX_ERROR = 0.1;
	static inline var LOD_MIN_TRIANGLES = 64;

	/**
		The MikkTSpace tangents of `count` vertices of `stride` floats (position at `xPos`, normal at `normalPos`,
		uv at `uvPos`), one per index : the triangles are 0,1,2 then 3,4,5... Returns 4 floats per vertex :
		the tangent and its sign.
	**/
	public static dynamic function mikktspace( vertices : haxe.io.Bytes, count : Int, stride : Int, xPos : Int, normalPos : Int, uvPos : Int, threshold = 180. ) : haxe.io.Bytes {
		#if (hl && !hl_disable_mikkt)
		var tangents = haxe.io.Bytes.alloc(count << 4);
		tangents.fill(0, tangents.length, 0);
		for( i in 0...count )
			tangents.setFloat(i << 4, 1);
		var m = new Mikktspace();
		m.buffer = @:privateAccess vertices.b;
		m.stride = stride;
		m.xPos = xPos;
		m.normalPos = normalPos;
		m.uvPos = uvPos;
		var indexes = new hl.Bytes(count << 2);
		for( i in 0...count )
			indexes.setI32(i << 2, i);
		m.indexes = indexes;
		m.indices = count;
		m.tangents = @:privateAccess tangents.b;
		m.tangentStride = 4;
		m.tangentPos = 0;
		m.compute(threshold);
		return tangents;
		#elseif (sys || nodejs)
		var data = new haxe.io.BytesOutput();
		data.writeInt32(count);
		data.writeInt32(stride);
		data.writeInt32(xPos);
		data.writeInt32(normalPos);
		data.writeInt32(uvPos);
		data.writeFullBytes(vertices, 0, count * stride * 4);
		data.writeInt32(count);
		for( i in 0...count )
			data.writeInt32(i);
		return run("mikktspace", data.getBytes(), threshold == 180 ? [] : ['$threshold'], "Failed to call 'mikktspace' executable required to generate tangent data. Please ensure it's in your PATH");
		#else
		throw "Tangent generation is not supported on this platform";
		#end
	}

	/**
		Optimizes a mesh in place : merges its identical vertices, simplifies it to `targetIndexCount` indexes when it
		is not negative (the LODs, with `targetError` relative to its size), then orders it for the vertex cache, the
		overdraw and the vertex fetch. `vertices` holds `vertexCount` vertices of `vertexSize` bytes, position first,
		`indexes` holds `indexCount` Int32. Returns the new counts, the data at the start of the buffers, or null when
		the platform cannot optimize.
	**/
	public static dynamic function optimize( vertices : haxe.io.Bytes, vertexCount : Int, vertexSize : Int, indexes : haxe.io.Bytes, indexCount : Int, targetIndexCount = -1, targetError = 0. ) : { vertexCount : Int, indexCount : Int } {
		#if (hl && hl_ver >= version("1.15.0"))
		var v = @:privateAccess vertices.b;
		var idx = @:privateAccess indexes.b;
		var remap = new hl.Bytes(vertexCount << 2);
		var uniqueVertexCount = MeshOptimizer.generateVertexRemap(remap, idx, indexCount, v, vertexCount, vertexSize);
		MeshOptimizer.remapIndexBuffer(idx, idx, indexCount, remap);
		MeshOptimizer.remapVertexBuffer(v, v, vertexCount, vertexSize, remap);
		vertexCount = uniqueVertexCount;
		if( targetIndexCount >= 0 )
			indexCount = MeshOptimizer.simplify(idx, idx, indexCount, v, vertexCount, vertexSize, targetIndexCount, targetError, MeshOptimizer.SimplifyOptions.LockBorder | MeshOptimizer.SimplifyOptions.Prune, null);
		MeshOptimizer.optimizeVertexCache(idx, idx, indexCount, vertexCount);
		MeshOptimizer.optimizeOverdraw(idx, idx, indexCount, v, vertexCount, vertexSize, 1.05);
		vertexCount = MeshOptimizer.optimizeVertexFetch(v, idx, indexCount, v, vertexCount, vertexSize);
		return { vertexCount : vertexCount, indexCount : indexCount };
		#elseif (sys || nodejs)
		var data = new haxe.io.BytesOutput();
		data.writeInt32(vertexCount);
		data.writeInt32(vertexSize);
		data.writeFullBytes(vertices, 0, vertexCount * vertexSize);
		data.writeInt32(indexCount);
		data.writeFullBytes(indexes, 0, indexCount << 2);
		var error = "Failed to call 'meshTools' executable required to generate optimized mesh. Please ensure it's in your PATH";
		var out = targetIndexCount >= 0 ? run("simplify", data.getBytes(), ['$targetIndexCount', '$targetError'], error) : run("optimize", data.getBytes(), [], error);
		vertexCount = out.getInt32(0);
		vertices.blit(0, out, 4, vertexCount * vertexSize);
		var pos = 4 + vertexCount * vertexSize;
		indexCount = out.getInt32(pos);
		indexes.blit(0, out, pos + 4, indexCount << 2);
		return { vertexCount : vertexCount, indexCount : indexCount };
		#else
		return null;
		#end
	}

	/**
		Writes to `out` the vertices of `vertices` that `indexes` uses, identical ones merged, and updates `indexes`.
		Returns the vertex count of `out`.
	**/
	public static dynamic function remapVertices( indexes : haxe.io.Bytes, indexCount : Int, vertices : haxe.io.Bytes, vertexCount : Int, vertexSize : Int, out : haxe.io.Bytes ) : Int {
		#if (hl && hl_ver >= version("1.16.0"))
		var idx = @:privateAccess indexes.b;
		var remap = new hl.Bytes(vertexCount << 2);
		var uniqueVertexCount = MeshOptimizer.generateVertexRemap(remap, idx, indexCount, @:privateAccess vertices.b, vertexCount, vertexSize);
		MeshOptimizer.remapIndexBuffer(idx, idx, indexCount, remap);
		MeshOptimizer.remapVertexBuffer(@:privateAccess out.b, @:privateAccess vertices.b, vertexCount, vertexSize, remap);
		return uniqueVertexCount;
		#else
		throw "Not supported on this platform";
		#end
	}

	/**
		Simplifies `indexes` in place toward `targetIndexCount` indexes, within `targetError` relative to the mesh size.
		With `weights`, the floats at `attributesOffset` bytes of each vertex count in the error, positions and
		attributes are updated in place, and `lock` holds a `SimplifyVertex` flag per vertex. Without `weights`,
		`attributesOffset` and `lock` are ignored. `resultError` receives the reached relative error as a Float32.
		Returns the new index count.
	**/
	public static dynamic function simplify( indexes : haxe.io.Bytes, indexCount : Int, vertices : haxe.io.Bytes, vertexCount : Int, vertexSize : Int, targetIndexCount : Int, targetError : Float, options : Int, attributesOffset : Int, weights : Array<Float>, lock : haxe.io.Bytes, resultError : haxe.io.Bytes ) : Int {
		#if (hl && hl_ver >= version("1.16.0"))
		var idx = @:privateAccess indexes.b;
		var v = @:privateAccess vertices.b;
		var err = @:privateAccess resultError.b;
		if( weights == null )
			return MeshOptimizer.simplify(idx, idx, indexCount, v, vertexCount, vertexSize, targetIndexCount, targetError, options, err);
		var w = new hl.Bytes(weights.length << 2);
		for( i => weight in weights )
			w.setF32(i << 2, weight);
		return MeshOptimizer.simplifyWithUpdate(idx, indexCount, v, vertexCount, vertexSize, v.offset(attributesOffset), vertexSize, w, weights.length, @:privateAccess lock.b, targetIndexCount, targetError, options, err);
		#else
		throw "Not supported on this platform";
		#end
	}

	/**
		Orders `indexes` for the vertex cache and the overdraw, then `vertices` for the vertex fetch, in place.
		Returns the count of vertices still used.
	**/
	public static dynamic function optimizeVertexOrder( indexes : haxe.io.Bytes, indexCount : Int, vertices : haxe.io.Bytes, vertexCount : Int, vertexSize : Int ) : Int {
		#if (hl && hl_ver >= version("1.16.0"))
		var idx = @:privateAccess indexes.b;
		var v = @:privateAccess vertices.b;
		MeshOptimizer.optimizeVertexCache(idx, idx, indexCount, vertexCount);
		MeshOptimizer.optimizeOverdraw(idx, idx, indexCount, v, vertexCount, vertexSize, 1.05);
		return MeshOptimizer.optimizeVertexFetch(v, idx, indexCount, v, vertexCount, vertexSize);
		#else
		throw "Not supported on this platform";
		#end
	}

	/**
		Simplifies a mesh, all its materials together, removing `decimation` of its triangles (0.75 keeps a quarter).
		`vertices` holds vertices of `stride` floats, position first, `materials` holds the Int32 indexes of each
		material, null when unused. The `size` floats at `offset` of each of `attributes` count in the error with
		`weight` and are updated, then made a unit vector again with `normalize`, the other floats are kept as is.
		Returns new vertices and indexes, empty when a material lost all its triangles, and the error relative to
		the bounding sphere radius. Returns null when the mesh has no triangles.
	**/
	public static dynamic function simplifyLod( vertices : haxe.io.Bytes, stride : Int, attributes : Array<LodAttribute>, materials : Array<haxe.io.Bytes>, decimation : Float, lockBorder : Bool ) : SimplifiedLod {
		#if (hl && hl_ver >= version("1.16.0"))
		return simplifyLodNative(vertices, stride, attributes, materials, decimation, lockBorder);
		#elseif (sys || nodejs)
		var data = new haxe.io.BytesOutput();
		data.writeInt32(stride);
		data.writeInt32(attributes.length);
		for( a in attributes ) {
			data.writeInt32(a.offset);
			data.writeInt32(a.size);
			data.writeDouble(a.weight);
			data.writeByte(a.normalize ? 1 : 0);
		}
		data.writeDouble(decimation);
		data.writeByte(lockBorder ? 1 : 0);
		data.writeInt32(vertices.length);
		data.writeFullBytes(vertices, 0, vertices.length);
		data.writeInt32(materials.length);
		for( m in materials ) {
			data.writeInt32(m == null ? -1 : m.length);
			if( m != null )
				data.writeFullBytes(m, 0, m.length);
		}
		var out = run("simplifyLod", data.getBytes(), [], "Failed to call 'meshTools' executable required to generate LODs. Please ensure one built with HashLink 1.16 is in your PATH");
		if( out.length == 0 )
			return null;
		var input = new haxe.io.BytesInput(out);
		var error = input.readDouble();
		var outVertices = input.read(input.readInt32());
		var outMaterials = [for( _ in 0...input.readInt32() ) {
			var length = input.readInt32();
			length < 0 ? null : input.read(length);
		}];
		return { vertices : outVertices, materials : outMaterials, error : error };
		#else
		throw "LOD generation is not supported on this platform";
		#end
	}

	public static function simplifyLodNative( source : haxe.io.Bytes, stride : Int, attributes : Array<LodAttribute>, materials : Array<haxe.io.Bytes>, decimation : Float, lockBorder : Bool ) : SimplifiedLod {
		var vertexSize = stride << 2;
		var sourceCount = Std.int(source.length / vertexSize);

		var parts = [];
		var vertexCount = 0, indexCount = 0;
		for( material => sourceIndexes in materials ) {
			if( sourceIndexes == null || sourceIndexes.length == 0 )
				continue;
			var indexes = sourceIndexes.sub(0, sourceIndexes.length);
			var vertices = haxe.io.Bytes.alloc(source.length);
			var count = remapVertices(indexes, indexes.length >> 2, source, sourceCount, vertexSize, vertices);
			parts.push({ material : material, firstVertex : vertexCount, vertexCount : count, vertices : vertices, indexes : indexes });
			vertexCount += count;
			indexCount += indexes.length >> 2;
		}
		if( parts.length == 0 )
			return null;

		var allVertices = haxe.io.Bytes.alloc(vertexCount * vertexSize);
		var allIndexes = haxe.io.Bytes.alloc(indexCount << 2);
		var owner = new haxe.ds.Vector<Int>(vertexCount);
		var pos = 0;
		for( p => part in parts ) {
			allVertices.blit(part.firstVertex * vertexSize, part.vertices, 0, part.vertexCount * vertexSize);
			for( i in 0...part.indexes.length >> 2 )
				allIndexes.setInt32((pos++) << 2, part.indexes.getInt32(i << 2) + part.firstVertex);
			for( v in 0...part.vertexCount )
				owner[part.firstVertex + v] = p;
		}

		var weights = [for( _ in 3...stride ) 0.];
		for( a in attributes )
			for( i in 0...a.size )
				weights[a.offset - 3 + i] = a.weight;
		var lock = lockSharedPositions(allVertices, vertexCount, vertexSize, allIndexes, indexCount, owner);

		var options = MeshOptimizer.SimplifyOptions.Permissive;
		if( lockBorder )
			options |= MeshOptimizer.SimplifyOptions.LockBorder;
		var targetIndexCount = hxd.Math.imin(indexCount, hxd.Math.imax(LOD_MIN_TRIANGLES, Std.int(indexCount * (1 - decimation) / 3)) * 3);
		var resultError = haxe.io.Bytes.alloc(4);
		var vertices = null;
		var lists : Array<Array<Int>> = null;
		for( attempt in 0...6 ) {
			vertices = allVertices.sub(0, allVertices.length);
			var indexes = allIndexes.sub(0, allIndexes.length);
			var count = simplify(indexes, indexCount, vertices, vertexCount, vertexSize, targetIndexCount, LOD_MAX_ERROR / (1 << attempt), options, 3 << 2, weights, lock, resultError);
			lists = [for( _ in parts ) []];
			for( t in 0...Std.int(count / 3) ) {
				var a = indexes.getInt32(t * 12), b = indexes.getInt32(t * 12 + 4), c = indexes.getInt32(t * 12 + 8);
				var p = owner[a];
				if( owner[b] != p || owner[c] != p )
					continue;
				var first = parts[p].firstVertex;
				lists[p].push(a - first);
				lists[p].push(b - first);
				lists[p].push(c - first);
			}
			var emptied = false;
			for( l in lists )
				if( l.length == 0 )
					emptied = true;
			if( !emptied )
				break;
		}

		var out = new haxe.io.BytesBuffer();
		var outVertexCount = 0;
		var outMaterials : Array<haxe.io.Bytes> = [for( _ in materials ) null];
		for( p => part in parts ) {
			var list = lists[p];
			var partIndexes = haxe.io.Bytes.alloc(list.length << 2);
			outMaterials[part.material] = partIndexes;
			if( list.length == 0 )
				continue;
			for( i => v in list )
				partIndexes.setInt32(i << 2, v);
			var partVertices = vertices.sub(part.firstVertex * vertexSize, part.vertexCount * vertexSize);
			var used = optimizeVertexOrder(partIndexes, list.length, partVertices, part.vertexCount, vertexSize);
			for( a in attributes )
				if( a.normalize )
					normalizeAttribute(partVertices, used, vertexSize, a.offset << 2, a.size);
			out.addBytes(partVertices, 0, used * vertexSize);
			for( i in 0...list.length )
				partIndexes.setInt32(i << 2, partIndexes.getInt32(i << 2) + outVertexCount);
			outVertexCount += used;
		}

		var bounds = new h3d.col.Bounds();
		for( v in 0...vertexCount ) {
			var p = v * vertexSize;
			bounds.addPos(allVertices.getFloat(p), allVertices.getFloat(p + 4), allVertices.getFloat(p + 8));
		}
		var error = resultError.getFloat(0) * bounds.dimension() / bounds.getBoundingSphereRadius();
		return { vertices : out.getBytes(), materials : outMaterials, error : error };
	}

	static function lockSharedPositions( vertices : haxe.io.Bytes, vertexCount : Int, vertexSize : Int, indexes : haxe.io.Bytes, indexCount : Int, owner : haxe.ds.Vector<Int> ) {
		var positions = haxe.io.Bytes.alloc(vertexCount * 12);
		for( v in 0...vertexCount )
			positions.blit(v * 12, vertices, v * vertexSize, 12);
		var positionIndexes = indexes.sub(0, indexCount << 2);
		var positionCount = remapVertices(positionIndexes, indexCount, positions, vertexCount, 12, haxe.io.Bytes.alloc(vertexCount * 12));
		var positionOwner = new haxe.ds.Vector<Int>(positionCount, -1);
		var shared = new haxe.ds.Vector<Bool>(positionCount, false);
		for( i in 0...indexCount ) {
			var p = positionIndexes.getInt32(i << 2);
			var o = owner[indexes.getInt32(i << 2)];
			if( positionOwner[p] < 0 )
				positionOwner[p] = o;
			else if( positionOwner[p] != o )
				shared[p] = true;
		}
		var lock = haxe.io.Bytes.alloc(vertexCount);
		for( i in 0...indexCount )
			if( shared[positionIndexes.getInt32(i << 2)] )
				lock.set(indexes.getInt32(i << 2), MeshOptimizer.SimplifyVertex.Protect);
		return lock;
	}

	static function normalizeAttribute( vertices : haxe.io.Bytes, vertexCount : Int, vertexSize : Int, offset : Int, size : Int ) {
		for( v in 0...vertexCount ) {
			var p = v * vertexSize + offset;
			var len = 0.;
			for( i in 0...size ) {
				var f = vertices.getFloat(p + (i << 2));
				len += f * f;
			}
			len = Math.sqrt(len);
			if( len > 1e-12 )
				for( i in 0...size )
					vertices.setFloat(p + (i << 2), vertices.getFloat(p + (i << 2)) / len);
		}
	}

	/**
		The convex hulls (V-HACD) of a mesh : `vertices` holds `vertexCount` positions of 3 Float32, `indexes` holds
		`triangleCount` triangles of 3 Int32.
	**/
	public static dynamic function convexHulls( vertices : haxe.io.Bytes, vertexCount : Int, indexes : haxe.io.Bytes, triangleCount : Int, maxConvexHulls : Int, resolution : Int ) : Array<ConvexHullData> {
		var out : Array<ConvexHullData> = [];
		#if (hl && hl_ver >= version("1.15.0"))
		var vhacd = new VHACD();
		var p = new VHACD.Parameters();
		p.maxConvexHulls = maxConvexHulls;
		p.maxResolution = resolution;
		vhacd.compute(@:privateAccess vertices.b, vertexCount, @:privateAccess indexes.b, triangleCount, p);
		var convexHullCount = vhacd.getConvexHullCount();
		if( convexHullCount == 0 )
			return null;
		var convexHull = new VHACD.ConvexHull();
		for( i in 0...convexHullCount ) {
			vhacd.getConvexHull(i, convexHull);
			var points = convexHull.points;
			var vertices = [for( k in 0...convexHull.pointCount * 3 ) points.getF64(k << 3)];
			var triangles = convexHull.triangles;
			var indexes = [for( k in 0...convexHull.triangleCount * 3 ) triangles.getI32(k << 2)];
			out.push({ vertices : vertices, indexes : indexes });
		}
		vhacd.release();
		#elseif (sys || nodejs)
		var data = new haxe.io.BytesOutput();
		data.writeInt32(vertexCount);
		data.writeFullBytes(vertices, 0, vertexCount * 12);
		data.writeInt32(triangleCount);
		data.writeFullBytes(indexes, 0, triangleCount * 12);
		var bytes = run("vhacd", data.getBytes(), ['$maxConvexHulls', '$resolution'], "Failed to call 'meshTools' executable required to generate collision data. Please ensure it's in your PATH (see tools/meshTools for build)");
		var pos = 0;
		inline function int() { var v = bytes.getInt32(pos); pos += 4; return v; }
		var convexHullCount = int();
		for( _ in 0...convexHullCount ) {
			var pointCount = int();
			var vertices = [for( k in 0...pointCount * 3 ) bytes.getDouble(pos + (k << 3))];
			pos += pointCount * 24;
			var triangleCount = int();
			var indexes = [for( k in 0...triangleCount * 3 ) bytes.getInt32(pos + (k << 2))];
			pos += triangleCount * 12;
			out.push({ vertices : vertices, indexes : indexes });
		}
		#end
		return out;
	}

	#if (sys || nodejs)
	static function run( command : String, data : haxe.io.Bytes, args : Array<String>, error : String ) : haxe.io.Bytes {
		var fileName = tmpFile(command + "_data");
		var outFile = fileName + ".out";
		sys.io.File.saveBytes(fileName, data);
		#if nodejs
		// no console window on Windows (an Electron app)
		var ret : Null<Int> = js.node.ChildProcess.spawnSync("meshTools", [command, fileName, outFile].concat(args), cast { stdio : "inherit", windowsHide : true }).status;
		if( ret == null ) ret = -1;
		#else
		var ret = try Sys.command("meshTools", [command, fileName, outFile].concat(args)) catch( e : Dynamic ) -1;
		#end
		sys.FileSystem.deleteFile(fileName);
		if( ret != 0 )
			throw error;
		var bytes = sys.io.File.getBytes(outFile);
		sys.FileSystem.deleteFile(outFile);
		return bytes;
	}

	static function tmpFile( name : String ) {
		var tmp = Sys.getEnv("TMPDIR");
		if( tmp == null ) tmp = Sys.getEnv("TMP");
		if( tmp == null ) tmp = Sys.getEnv("TEMP");
		if( tmp == null ) tmp = ".";
		return tmp+"/"+name+Date.now().getTime()+"_"+Std.random(0x1000000)+".bin";
	}
	#end

}
