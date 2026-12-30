package h3d.prim;

import hxd.fs.FileConfig;

#if !macro
typedef ModelDataInput = {
	var resourceDirectory : String;
	var resourceName : String;
	var objectName : String;
	var hmd : HMDModel;
	var skin : h3d.scene.Skin;
	var collide : Dynamic;
}
#end

typedef ModelProps = {
	lodConfig: Array<Float>,
	dynamicBones: Array<Dynamic>
}

class ModelDatabase {

	public static var FILE_NAME = "model.props";
	public static var DEFAULT_CONFIG_ENTRY = "default";

	public static var LOD_CONFIG = "lodConfig";
	public static var GENERATED_LODS = "lods";
	public static var CULLING_RATIO_CONFIG = "cullingRatio";
	public static var DYN_BONES_CONFIG = "dynamicBones";
	public static var DYN_CHAINS_CONFIG = "dynamicChains";
	public static var COLLIDE_CONFIG = "collide";

	public var defaultProps : { lodConfig : Array<Float>, dynamicBones : Array<Dynamic> } = {
		lodConfig: [ 0.5, 0.2, 0.01],
		dynamicBones: null
	}

	public static var db : Map<String, Dynamic> = new Map();
	var baseDir(get, never) : String;
	var fileConfig : FileConfig<Dynamic>;

	function new() {
		fileConfig = new FileConfig<ModelProps>("", FILE_NAME, defaultProps);
		#if !macro
		fileConfig.loadConfig = (parent : ModelProps, obj : ModelProps) -> {
			obj = Reflect.field(obj, h3d.prim.ModelDatabase.ModelDatabase.DEFAULT_CONFIG_ENTRY);
			var res = @:privateAccess fileConfig.mergeRec(parent, obj);

			// Merge arrays entries
			if (parent?.dynamicBones != null && obj?.dynamicBones != null) {
				var tmpMap = new Map<String, Dynamic>();
				for (j in parent.dynamicBones)
					tmpMap.set(j.name, j);
				for (j in obj.dynamicBones)
					tmpMap.set(j.name, j);

				res.dynamicBones = [ for (k in tmpMap.keys()) tmpMap.get(k) ];
			}

			return res;
		}
		#end
	}

	function get_baseDir() return '';

	function getFilePath( directory : String ) {
		return directory == null || directory == "" ? FILE_NAME : directory + "/" + FILE_NAME;
	}

	function getRootData( directory : String ) {
		if( directory == null )
			return null;
		var cached = ModelDatabase.db.get(directory);
		if( cached != null )
			return cached;
		var file = getFilePath(directory);
		#if macro
		if ( !haxe.io.Path.isAbsolute(file) )
			file = haxe.macro.Context.definedValue("resourcesPath") + file;
		var value = try haxe.Json.parse(sys.io.File.getBytes(file).toString()) catch( e : hxd.res.NotFound ) {};
		#else
		var fs = Std.downcast(hxd.res.Loader.currentInstance.fs, hxd.fs.LocalFileSystem);
		if ( fs != null && haxe.io.Path.isAbsolute(file) )
			file = file.substr(fs.baseDir.length);
		var value = try haxe.Json.parse(hxd.res.Loader.currentInstance.load(file).toText()) catch( e : hxd.res.NotFound ) {};
		#end
		ModelDatabase.db.set(directory, value);
		return value;
	}

	function getModelData( directory : String, resourceName : String, modelName : String ) {
		var key = resourceName + "/" + modelName;
		var rootData = getRootData(directory);
		cleanOldModelData(rootData, key);
		return Reflect.field(rootData, key);
	}

	// Used to clean previous version of modelDatabase, should be removed after some time
	function cleanOldModelData( rootData : Dynamic, key : String) {
		var oldKey = '${key}_LOD0';

		var oldLodConfig = Reflect.field(rootData, LOD_CONFIG);
		if (oldLodConfig != null) {
			for (f in Reflect.fields(oldLodConfig)) {
				if (key.indexOf(f) < 0 && oldKey.indexOf(f) < 0)
					continue;

				var c = Reflect.field(oldLodConfig, f);

				var newData = { "lodConfig" : c };
				Reflect.setField(rootData, key, newData);

				// Remove old entry
				Reflect.deleteField(oldLodConfig, f);
				Reflect.setField(rootData, LOD_CONFIG, oldLodConfig);
			}

			if (oldLodConfig == null || Reflect.fields(oldLodConfig).length == 0)
				Reflect.deleteField(rootData, LOD_CONFIG);
		}

		oldLodConfig = Reflect.field(rootData, oldKey);
		if (oldLodConfig != null) {
			Reflect.deleteField(rootData, oldKey);
			Reflect.setField(rootData, key, oldLodConfig);
		}
	}

	#if !macro
	function saveModelData( directory : String, resourceName : String, modelName : String, data : Dynamic ) {
		var file = getFilePath(directory);

		var rootData = getRootData(directory);
		var key = resourceName + "/" + modelName;
		if (data == null || Reflect.fields(data).length == 0)
			Reflect.deleteField(rootData, key);
		else
			Reflect.setField(rootData, key, data);

		#if ((sys || nodejs) && !usesys)
		var fs = Std.downcast(hxd.res.Loader.currentInstance.fs, hxd.fs.LocalFileSystem);
		if( fs != null && !haxe.io.Path.isAbsolute(file) )
			file = fs.baseDir + file;
		if( rootData == null || Reflect.fields(rootData).length == 0 )
			(try sys.FileSystem.deleteFile(file) catch( e : Dynamic ) {});
		else
			sys.io.File.saveContent(file, haxe.Json.stringify(rootData, "\t"));
		#else
		throw "Can't save model props database " + file;
		#end
	}


	function loadLodConfig( input : ModelDataInput, data : Dynamic ) {
		var c = Reflect.field(data, LOD_CONFIG);
		if (c == null || input.hmd == null)
			return;
		@:privateAccess input.hmd.lodConfig = c;
	}

	function loadCullingRatio( input : ModelDataInput, data : Dynamic ) {
		var c = Reflect.field(data, CULLING_RATIO_CONFIG);
		if (c == null || input.hmd == null)
			return;
		@:privateAccess input.hmd.cullingScreenRatio = c;
	}

	function loadDynamicChainsConfig( input : ModelDataInput, data : Dynamic ) {
		var c : Array<Dynamic> = Reflect.field(data, DYN_CHAINS_CONFIG);
		if (c == null || input.skin == null)
			return;

		var skinData = input.skin.getSkinData();
		skinData.dynamicChains.resize(0);
		for (conf in c) {
			var chain = new h3d.anim.skin.DynamicChain(conf.anchor);
			chain.load(conf);
			skinData.dynamicChains.push(chain);
		}
		for (chain in skinData.dynamicChains)
			chain.apply(skinData);

		input.skin.setSkinData(skinData);
	}

	function loadDynamicBonesConfig( input : ModelDataInput, data : Dynamic ) {
		var c : Array<Dynamic> = Reflect.field(data, DYN_BONES_CONFIG);
		if (c == null || input.skin == null)
			return;

		function getJointConf(j: h3d.anim.Skin.Joint) {
			for (jConf in c)
				if (jConf.name == j.name)
					return jConf;

			return null;
		}

		var skinData = input.skin.getSkinData();
		for (j in skinData.allJoints) {
			var jConf = getJointConf(j);
			if (jConf == null)
				continue;

			var newJ = new h3d.anim.Skin.DynamicJoint();
			newJ.damping = jConf.damping;
			newJ.resistance = jConf.resistance;
			newJ.slackness = jConf.slackness;
			newJ.stiffness = jConf.stiffness;
			newJ.additive = jConf.additive;
			newJ.lockAxis = jConf.lockAxis == null ? new Vector(0, 0, 0): new Vector(jConf.lockAxis?.x, jConf.lockAxis?.y, jConf.lockAxis?.z);
			newJ.globalForce = new Vector(jConf.globalForce.x, jConf.globalForce.y, jConf.globalForce.z);
			skinData.replaceJoint(j, newJ);
		}

		input.skin.setSkinData(skinData);
	}


	function saveLodConfig( input : ModelDataInput, data : Dynamic ) @:privateAccess {
		var isDefaultConfig = true;
		var defaultConfig = getDefaultLodConfig(input.resourceDirectory);

		if (input.hmd.lodConfig != null) {
			if (defaultConfig.length != input.hmd.lodConfig.length)
				isDefaultConfig = false;

			for (idx in 0...input.hmd.lodConfig.length) {
				if (defaultConfig[idx] != input.hmd.lodConfig[idx]) {
					isDefaultConfig = false;
					break;
				}
			}
		}

		if (!isDefaultConfig) {
			var c = [];
			for (idx in 0...(input.hmd.lodCount() - 1)) {
				if (idx >= input.hmd.lodConfig.length)
					c[idx] = 0.;
				else
					c[idx] = input.hmd.lodConfig[idx];
			}
			Reflect.setField(data, LOD_CONFIG, c);
		}
		else
			Reflect.deleteField(data, LOD_CONFIG);
	}

	function saveCullingRatio( input : ModelDataInput, data : Dynamic ) {
		var cullingRatio = input.hmd.getCullingScreenRatio();
		if (cullingRatio == 0.)
			Reflect.deleteField(data, CULLING_RATIO_CONFIG);
		else
			Reflect.setField(data, CULLING_RATIO_CONFIG, cullingRatio);
	}

	function saveDynamicChainsConfig( input : ModelDataInput, data : Dynamic ) {
		if (input.skin == null)
			return;

		var chains = input.skin.getSkinData().dynamicChains;
		if (chains.length == 0)
			Reflect.deleteField(data, DYN_CHAINS_CONFIG);
		else
			Reflect.setField(data, DYN_CHAINS_CONFIG, [for (c in chains) c.save()]);
	}

	function saveDynamicBonesConfig( input : ModelDataInput, data : Dynamic ) {
		if (input.skin == null)
			return;

		function getJointConf(name : String, j : h3d.anim.Skin.DynamicJoint) {
			return {
				name: name,
				slackness: j.slackness,
				stiffness: j.stiffness,
				resistance: j.resistance,
				damping: j.damping,
				additive: j.additive,
				globalForce: j.globalForce,
				lockAxis: j.lockAxis
			};
		}

		var skinData = input.skin.getSkinData();
		var chainConfs = new Map<String, Dynamic>();
		for (chain in skinData.dynamicChains) {
			for (j in chain.getJoints(skinData))
				chainConfs.set(j.joint.name, getJointConf(j.joint.name, chain.makeJoint()));
		}

		var dynamicJoints = [];
		for (j in skinData.allJoints) {
			var dynJ = Std.downcast(j, h3d.anim.Skin.DynamicJoint);
			if (dynJ == null)
				continue;

			var jConf = getJointConf(dynJ.name, dynJ);
			var chainConf = chainConfs.get(dynJ.name);
			if (chainConf == null || haxe.Json.stringify(chainConf) != haxe.Json.stringify(jConf))
				dynamicJoints.push(jConf);
		}

		var isDefaultConfig = true;
		if (dynamicJoints.length > 0) {
			var defaultConfig : Array<Dynamic> = getDefaultDynamicBonesConfig(input.resourceDirectory);
			if (defaultConfig == null)
				defaultConfig = [];

			var tmpMap = new Map<String, Dynamic>();
			for (j in defaultConfig) {
				if (!chainConfs.exists(j.name))
					tmpMap.set(j.name, j);
			}
			for (jConf in dynamicJoints) {
				var def = tmpMap.get(jConf.name);
				if (def == null || haxe.Json.stringify(def) != haxe.Json.stringify(jConf)) {
					tmpMap.set(jConf.name, jConf);
					isDefaultConfig = false;
				}
			}

			dynamicJoints = [ for (k in tmpMap.keys()) tmpMap.get(k) ];
		}

		if (isDefaultConfig || dynamicJoints.length == 0) {
			Reflect.deleteField(data, DYN_BONES_CONFIG);
			return;
		}

		Reflect.setField(data, DYN_BONES_CONFIG, dynamicJoints);
	}

	function saveCollideConfig( input : ModelDataInput, data : Dynamic ) {
		if ( !Reflect.hasField(input.collide, COLLIDE_CONFIG) )
			Reflect.deleteField(data, COLLIDE_CONFIG);
		else
			Reflect.setField(data, COLLIDE_CONFIG, Reflect.field(input.collide, COLLIDE_CONFIG));
	}

	public function getDefaultLodConfig( dir : String ) : Array<Float> {
		return fileConfig.getConfig(dir).lodConfig;
	}

	public function getDefaultDynamicBonesConfig( dir : String ) : Array<Dynamic> {
		return fileConfig.getConfig(dir).dynamicBones;
	}


	public function loadModelProps( input : ModelDataInput ) {
		var data : Dynamic = getModelData(input.resourceDirectory, input.resourceName, input.objectName);
		if (data == null)
			return;

		loadLodConfig(input, data);
		loadDynamicChainsConfig(input, data);
		loadDynamicBonesConfig(input, data);
		loadCullingRatio(input, data);
	}

	public function saveModelProps( input : ModelDataInput ) {
		var data : Dynamic = getModelData(input.resourceDirectory, input.resourceName, input.objectName);
		if( data == null )
			data = {};

		saveLodConfig(input, data);
		saveDynamicChainsConfig(input, data);
		saveDynamicBonesConfig(input, data);
		saveCollideConfig(input, data);
		saveCullingRatio(input, data);

		saveModelData(input.resourceDirectory, input.resourceName, input.objectName, data);
	}
	#end

	public static var current = new ModelDatabase();
}