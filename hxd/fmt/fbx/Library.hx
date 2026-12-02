package hxd.fmt.fbx;
import haxe.io.Bytes;
using hxd.fmt.fbx.Data;
import hxd.fmt.hmd.Data;
import hxd.fmt.Library.writeFloat;
import hxd.fmt.Library.writePrec;
import hxd.fmt.Library.flushPrec;
import h3d.col.Point;

import haxe.xml.Access;

class TmpObject {
	public var index : Int;
	public var model : FbxNode;
	public var parent : TmpObject;
	public var isJoint : Bool;
	public var isMesh : Bool;
	public var childs : Array<TmpObject>;
	#if !(dataOnly || macro)
	public var obj : h3d.scene.Object;
	#end
	public var joint : h3d.anim.Skin.Joint;
	public var skin : TmpObject;
	public var rootJoints : Array<TmpObject>;
	public function new() {
		childs = [];
	}
}

private class AnimCurve {
	public var def : DefaultMatrixes;
	public var object : String;
	public var t : { t : Array<Float>, x : Array<Float>, y : Array<Float>, z : Array<Float> };
	public var r : { t : Array<Float>, x : Array<Float>, y : Array<Float>, z : Array<Float> };
	public var s : { t : Array<Float>, x : Array<Float>, y : Array<Float>, z : Array<Float> };
	public var a : { t : Array<Float>, v : Array<Float> };
	public var fov : { t : Array<Float>, v : Array<Float> };
	public var roll : { t : Array<Float>, v : Array<Float> };
	public var uv : Array<{ t : Float, u : Float, v : Float }>;
	public function new(def, object) {
		this.def = def;
		this.object = object;
	}
}

class DefaultMatrixes {
	public var trans : Null<Point>;
	public var scale : Null<Point>;
	public var rotate : Null<Point>;
	public var preRot : Null<Point>;
	public var wasRemoved : Null<Int>;

	public var transPos : h3d.Matrix;

	public function new() {
	}

	public static inline function rightHandToLeft( m : h3d.Matrix ) {
		// if [x,y,z] is our original point and M the matrix
		// in right hand we have [x,y,z] * M = [x',y',z']
		// we need to ensure that left hand matrix convey the x axis flip,
		// in order to have [-x,y,z] * M = [-x',y',z']
		m._12 = -m._12;
		m._13 = -m._13;
		m._21 = -m._21;
		m._31 = -m._31;
		m._41 = -m._41;
	}

	public function fromMatrix(m : h3d.Matrix) {
		trans = m.getPosition();
		scale = m.getScale();
		rotate = m.getEulerAngles();
	}

	public function toMatrix(leftHand) {
		var m = new h3d.Matrix();
		m.identity();
		if( scale != null ) m.scale(scale.x, scale.y, scale.z);
		if( rotate != null ) m.rotate(rotate.x, rotate.y, rotate.z);
		if( preRot != null ) m.rotate(preRot.x, preRot.y, preRot.z);
		if( trans != null ) m.translate(trans.x, trans.y, trans.z);
		if( leftHand ) rightHandToLeft(m);
		return m;
	}

	public function toQuaternion(leftHand) {
		var m = new h3d.Matrix();
		m.identity();
		if( rotate != null ) m.rotate(rotate.x, rotate.y, rotate.z);
		if( preRot != null ) m.rotate(preRot.x, preRot.y, preRot.z);
		if( leftHand ) rightHandToLeft(m);
		var q = new h3d.Quat();
		q.initRotateMatrix(m);
		return q;
	}

}

class Library extends hxd.fmt.Library {

	var root : FbxNode;
	var ids : Map<Int,FbxNode>;
	var connect : Map<Int,Array<Int>>;
	var namedConnect : Map<Int,Map<String,Int>>;
	var invConnect : Map<Int,Array<Int>>;
	var leftHand : Bool;
	var defaultModelMatrixes : Map<Int,DefaultMatrixes>;
	var uvAnims : Map<String, Array<{ t : Float, u : Float, v : Float }>>;
	var isMaya : Bool;
	var midsSortRemap : Map<Int, Int>;

	/**
		The FBX version that was decoded
	**/
	public var version : Float = 0.;

	/**
		Allows to prevent some terminal unskinned joints to be removed, for instance if we want to track their position
	**/
	public var keepJoints : Map<String,Bool>;

	/**
		Allows to skip some objects from being processed as if they were not part of the FBX
	**/
	public var skipObjects : Map<String,Bool>;

	/**
		Remove unskinned terminal joints that are not named in a special manner
	**/
	public var optimizeSkin = true;

	/**
		Consider unskinned joints to be simple objects
	**/
	public var unskinnedJointsAsObjects : Bool;

	public var allowVertexColor : Bool = true;

	/**
		Convert centimeters to meters and axis to Z-up (Maya FBX export)
	**/
	public var normalizeScaleOrient : Bool = true;

	/**
		Use the legacy system to convert scale and axis of FBX file
	**/
	public var legacyScaleAxisConversion : Bool = false;

	/**
		Use the legacy system to import skinned mesh of FBX file
	**/
	public var legacySkinImport : Bool = false;

	public function new( fileName ) {
		super(fileName);
		root = { name : "Root", props : [], childs : [] };
		keepJoints = new Map();
		skipObjects = new Map();
		reset();
	}

	function reset() {
		ids = new Map();
		connect = new Map();
		namedConnect = new Map();
		invConnect = new Map();
		defaultModelMatrixes = new Map();
	}

	public function loadFile( data : Bytes ) {
		load(Parser.parse(data));
	}

	override function setConvertParams( params : Dynamic, localParams : Dynamic ) {
		super.setConvertParams(params, localParams);
		if( params != null ) {
			if( params.legacyScaleAxisConversion != null )
				legacyScaleAxisConversion = params.legacyScaleAxisConversion;
			if( params.legacySkinImport != null )
				legacySkinImport = params.legacySkinImport;
		}
	}

	public function load( root : FbxNode ) {
		reset();
		this.root = root;

		version = root.get("FBXHeaderExtension.FBXVersion").props[0].toInt() / 1000;
		if( Std.int(version) != 7 )
			throw "FBX Version 7.x required : use FBX 2010 export";

		for( p in root.getAll("FBXHeaderExtension.SceneInfo.Properties70.P") )
			if( p.props[0].toString() == "Original|ApplicationName" ) {
				isMaya = p.props[4].toString().toLowerCase().indexOf("maya") >= 0;
				break;
			}

		for( c in root.childs )
			init(c);

		if (legacyScaleAxisConversion) {
			if (normalizeScaleOrient)
				legacyUpdateModelScale();
		}
		else {
			// Update model data based on axis specified in FBX header
			updateModelAxis();

			// Update model data based on scale specified in FBX header
			if (normalizeScaleOrient)
				updateModelScale();
		}

		// init properties
		for (m in getAllModels()) {
			for (p in m.getAll("Properties70.P")) {
				var pName = p.props[0].toString();
				if (pName == "UDP3DSMAX" || pName == "Events") {
					switch (p.props[1].toString()) {
						case "KString":
							var userProps = p.props[4].toString().split("&cr;&lf;");
							for (p in userProps) {
								var pl = p.split("=");
								var pname = StringTools.trim(pl.shift());
								var pval = StringTools.trim(pl.join("="));
								switch( pname ) {
									case "UV" if( pval != "" ):
										var xml = try Xml.parse(pval) catch( e : Dynamic ) throw "Invalid UV data in " + m.getName();
										var frames = [for( f in new Access(xml.firstElement()).elements ) { var f = f.innerData.split(" ");  { t : Std.parseFloat(f[0]) * 9622116.25, u : Std.parseFloat(f[1]), v : Std.parseFloat(f[2]) }} ];
										if( uvAnims == null ) uvAnims = new Map();
										uvAnims.set(m.getName(), frames);
									case "Events":
										var xml = try Xml.parse(pval) catch( e : Dynamic ) throw "Invalid Events data in " + m.getName();
										animationEvents = [for( f in new Access(xml.firstElement()).elements ) { var f = f.innerData.split(" ");  { frame : Std.parseInt(f.shift()), data : StringTools.trim(f.join(" ")) }} ];
									default:
								}
							}
						case "Enum":
							var enumValues = p.props[5].toString().split("~");

							var animationCurveId = null;
							var animationCurve : FbxNode = null;
							var connections = this.root.get("Connections");
							for (c in connections.childs) {
								if (c.hasProp(PString("d|Events"))) {
									animationCurveId = c.props[1];
									break;
								}
							}

							var animationCurves = this.root.getAll("Objects.AnimationCurve");
							for (a in animationCurves) {
								if (a.hasProp(animationCurveId)) {
									animationCurve = a;
									break;
								}
							}

							animationEvents = [];
							if (animationCurve != null) {
								for (f => e in animationCurve.get("KeyValueFloat").getFloats()) {
									if (e == 0) continue;
									animationEvents.push({ { frame: f, data: enumValues[Std.int(e)] } });
								}
							}
						default:
					}
				}
			}
		}
	}

	function toFloats( n : FbxNode ) {
		return switch( n.props[0] ) {
		case PInts(vl):
			var vl = [for( v in vl ) (v:Float)];
			n.props[0] = PFloats(vl);
			vl;
		case PFloats(vl):
			vl;
		default:
			throw n.props[0]+" should be floats ";
		}
	}

	function getAllModels() {
		return this.root.getAll("Objects.Model");
	}

	function getRootModels() {
		return [for( m in getAllModels() ) if( isRootModel(m) ) m];
	}

	function isRootModel( m ) {
		return getParent(m,"Model",true) == null;
	}

	function legacyUpdateModelScale() {
		var unitScale = 1;
		var originScale = 1;
		var upAxis = 1;
		var originalUpAxis = 2;
		for( p in root.getAll("GlobalSettings.Properties70.P") ) {
			switch( p.props[0].toString() ) {
			case "UnitScaleFactor": unitScale = p.props[4].toInt();
			case "OriginalUnitScaleFactor": originScale = p.props[4].toInt();
			case "UpAxis": upAxis = p.props[4].toInt();
			case "OriginalUpAxis": originalUpAxis = p.props[4].toInt();
			default:
			}
		}
		var scaleFactor : Float = unitScale == 100 && originScale == 1 ? 100 : 1;
		var geometryScaleFactor = scaleFactor;

		if( upAxis == 1 ) // Y-up
			legacyUpdateModelAxis(originalUpAxis);

		var app = "";
		for( p in root.getAll("FBXHeaderExtension.SceneInfo.Properties70.P") )
			switch( p.props[0].toString() ) {
			case "LastSaved|ApplicationName": app = p.props[4].toString();
			default:
			}
		if( app.indexOf("Blender") >= 0 && unitScale == originScale ) {
			if ( unitScale == 0 ) scaleFactor = 1; // 0.9999999776482582 scale turning into 0
			else scaleFactor = unitScale / 100; // Adjust blender output scaling
		}

		if( scaleFactor == 1 && geometryScaleFactor == 1 )
			return;

		// scale on geometry
		if( geometryScaleFactor != 1 ) {
			for( g in this.root.getAll("Objects.Geometry.Vertices").concat(this.root.getAll("Objects.Geometry.Shape.Vertices")) ) {
				var v = toFloats(g);
				for( i in 0...v.length )
					v[i] = v[i] / geometryScaleFactor;
			}
		}

		if( scaleFactor == 1 )
			return;

		// scale on root models
		for( m in getAllModels() ) {
			var isRoot = isRootModel(m);
			for( p in m.getAll("Properties70.P") )
				switch( p.props[0].toString() ) {
				case "Lcl Scaling" if( isRoot ):
					for( idx in [4,5,6] ) {
						var v = p.props[idx].toFloat();
						p.props[idx] = PFloat(v * scaleFactor);
					}
				case "Lcl Translation", "GeometricTranslation" if( !isRoot ):
					for( idx in [4,5,6] ) {
						var v = p.props[idx].toFloat();
						p.props[idx] = PFloat(v / scaleFactor);
					}
				case "GeometricTranslation":
					for( idx in [4,5,6] ) {
						var v = p.props[idx].toFloat();
						p.props[idx] = PFloat(v / scaleFactor);
					}
				default:
				}
		}

		// scale blender's geometry transform
		if (app.indexOf("Blender") >= 0) {
			for( m in getAllModels() ) {
				for( p in m.getAll("Properties70.P") ) {
					if (p.props[0].toString() == "Lcl Translation" || p.props[0].toString() == "GeometricTranslation") {
						for( idx in [4,5,6] ) {
							var v = p.props[idx].toFloat();
							p.props[idx] = PFloat(v * scaleFactor);
						}
					}
				}
			}
		}

		// scale on skin
		for( t in this.root.getAll("Objects.Deformer.Transform") ) {
			var m = toFloats(t);
			m[12] /= scaleFactor;
			m[13] /= scaleFactor;
			m[14] /= scaleFactor;
		}
		// scale on animation
		for( n in this.root.getAll("Objects.AnimationCurveNode") ) {
			var name = n.getName();
			var model = getParent(n,"Model",true);
			var isRoot = model != null && getParent(model,"Model",true) == null;
			for( p in n.getAll("Properties70.P") )
				switch( p.props[0].toString() ) {
				case "d|X", "d|Y", "d|Z" if( name == "T" && !isRoot ): p.props[4] = PFloat(p.props[4].toFloat() / scaleFactor);
				case "d|X", "d|Y", "d|Z" if( name == "S" && isRoot ): p.props[4] = PFloat(p.props[4].toFloat() * scaleFactor);
				default:
				}
			for( c in getChilds(n,"AnimationCurve") ) {
				var vl = toFloats(c.get("KeyValueFloat"));
				switch( name ) {
				case "T" if( !isRoot ):
					for( i in 0...vl.length )
						vl[i] = vl[i] / scaleFactor;
				case "S" if( isRoot ):
					for( i in 0...vl.length )
						vl[i] = vl[i] * scaleFactor;
				default:
				}
			}
		}
	}

	function legacyUpdateModelAxis( originalUpAxis : Int ) {
		switch( originalUpAxis ) {
			case 2: // Original Axis Z - Maya & 3DS Max
				for( rootObject in getRootModels() ) {
					var props = rootObject.get("Properties70");
					for( c in props.childs ) {
						if( c.props[0].toString() == "PreRotation" && c.props[4].toFloat() == -90 && c.props[5].toFloat()== 0 && c.props[6].toFloat() == 0 ) {
							for( c2 in props.childs ) {
								if( c2.props[0].toString() == "Lcl Translation") {
									var temp = c2.props[5].toFloat();
									c2.props[5] = PFloat(-c2.props[6].toFloat());
									c2.props[6] = PFloat(temp);
								}
							}

							props.childs.remove(c);
							break;
						}
					}
				}
			case -1, 1: // Original Axis -Y or Y - Blender & Maya
				for( m in getRootModels() ) {
					var needPreRot = true;
					for( c in root.getAll("GlobalSettings.Properties70.P") ) {
						if( c.props[0].toString() == "PreRotation" && c.props[4].toFloat() == 90 && c.props[5].toFloat()== 0 && c.props[6].toFloat() == 0 ) {
							needPreRot = false;
							break;
						}
					}
					if( needPreRot ) {
						var preRotProp : FbxNode = {name : "P", props : [PString("PreRotation"), PString("Vector3D"), PString("Vector"), PString(""), PFloat(90),PFloat(0),PFloat(0)], childs : []};
						m.get("Properties70").childs.insert(0, preRotProp);
					}
				}
			default:
				throw "From Y-up to Z-up with orginalUpAxis = " + originalUpAxis + " not implemented.";
		}
	}

	function updateModelScale() {
		var unitScaleFactor = 1.;
		var originalUnitScaleFactor = 1.;
		for( p in root.getAll("GlobalSettings.Properties70.P") ) {
			switch( p.props[0].toString() ) {
				case "UnitScaleFactor": unitScaleFactor = p.props[4].toFloat();
				case "OriginalUnitScaleFactor": originalUnitScaleFactor = p.props[4].toFloat();
				default:
			}
		}

		// FBX file scale is relative to CM, must be converted to M
		var factor = unitScaleFactor * 0.01;
		if (factor == 1) return;

		// Scale on geometry
		for( g in this.root.getAll("Objects.Geometry.Vertices").concat(this.root.getAll("Objects.Geometry.Shape.Vertices")) ) {
			var v = toFloats(g);
			for( i in 0...v.length )
				v[i] = v[i] * factor;
		}

		// Scale translation
		for (m in getAllModels()) {
			for (p in m.getAll("Properties70.P")) {
				if (p.props[0].toString() == "Lcl Translation" || p.props[0].toString() == "GeometricTranslation") {
					for (idx in [4,5,6]) {
						var v = p.props[idx].toFloat();
						p.props[idx] = PFloat(v * factor);
					}
				}
			}
		}

		// Scale on skin : the bind matrices of the deformers are in the same unit as the geometry
		for( t in this.root.getAll("Objects.Deformer.Transform") ) {
			var m = toFloats(t);
			m[12] *= factor;
			m[13] *= factor;
			m[14] *= factor;
		}

		// Scale on animation : the translations as the Lcl Translation of every model above (the scale is unchanged)
		for (n in this.root.getAll("Objects.AnimationCurveNode")) {
			if (n.getName() != "T")
				continue;
			for (p in n.getAll("Properties70.P")) {
				switch( p.props[0].toString() ) {
					case "d|X", "d|Y", "d|Z": p.props[4] = PFloat(p.props[4].toFloat() * factor);
					default:
				}
			}
			for (c in getChilds(n,"AnimationCurve")) {
				var vl = toFloats(c.get("KeyValueFloat"));
				for( i in 0...vl.length )
					vl[i] = vl[i] * factor;
			}
		}
	}

	function updateModelAxis() {
		var originalUpAxis = "2";
		var upAxis = "1";
		var frontAxis = "2";

		for (p in root.getAll("GlobalSettings.Properties70.P")) {
			switch (p.props[0].toString()) {
				case "FrontAxis": frontAxis = '${p.props[4].toInt()}';
				case "FrontAxisSign": frontAxis = (p.props[4].toInt() == -1) ? '-${frontAxis}' : frontAxis;
				case "UpAxis": upAxis = '${p.props[4].toInt()}';
				case "UpAxisSign": upAxis = (p.props[4].toInt() == -1) ? '-${upAxis}' : upAxis;
				case "OriginalUpAxis": originalUpAxis = '${p.props[4].toInt()}';
				case "OriginalUpAxisSign": originalUpAxis = (p.props[4].toInt() == -1) ? '-${originalUpAxis}' : originalUpAxis;
				default:
			}
		}

		// Convert model if front axis isn't matching heaps's front axis
		var preRot = new h3d.Vector(0, 0, 0);
		if (frontAxis != "-0") {
			switch (frontAxis) {
				case "1" if (upAxis == "2"): preRot.z = 90;
				case "-1" if (upAxis == "2"): preRot.z = -90;
				case "2" if (upAxis == "1"): preRot.x = 90; preRot.z = -90;
				case "-2" if (upAxis == "1"): preRot.x = 90; preRot.z = 90;
				default: 'Front axis $frontAxis is not supported';
			}
		}

		for (rootObject in getRootModels()) {
			var props = rootObject.get("Properties70");
			var added = false;
			for (c in props.childs) {
				if (c.props[0].toString() != "PreRotation")
					continue;
				c.props[4] = PFloat((c.props[4].toFloat() + preRot.x) % 360);
				c.props[5] = PFloat((c.props[5].toFloat() + preRot.y) % 360);
				c.props[6] = PFloat((c.props[6].toFloat() + preRot.z) % 360);
				added = true;
				break;
			}

			if (!added) {
				var preRotProp : FbxNode = { name : "P", props : [PString("PreRotation"), PString("Vector3D"), PString("Vector"), PString(""), PFloat(preRot.x), PFloat(preRot.y), PFloat(preRot.z)], childs : [] };
				rootObject.get("Properties70").childs.insert(0, preRotProp);
			}
		}
	}

	function convertPoints( a : Array<Float> ) {
		var p = 0;
		for( i in 0...Std.int(a.length / 3) ) {
			a[p] = -a[p]; // inverse X axis
			p += 3;
		}
	}

	public function leftHandConvert() {
		if( leftHand ) return;
		leftHand = true;
		for( g in root.getAll("Objects.Geometry") ) {
			for( v in g.getAll("Vertices") )
				convertPoints(v.getFloats());
			for( v in g.getAll("LayerElementNormal.Normals") )
				convertPoints(v.getFloats());
		}
		for ( s in root.getAll("Objects.Geometry.Shape") ) {
			for ( v in s.getAll("Vertices") )
				convertPoints(v.getFloats());
			for ( v in s.getAll("Normals") )
				convertPoints(v.getFloats());
			for ( v in s.getAll("Tangents") )
				convertPoints(v.getFloats());
			for ( v in s.getAll("Binormals") )
				convertPoints(v.getFloats());
		}
	}

	function init( n : FbxNode ) {
		switch( n.name ) {
		case "Connections":
			for( c in n.childs ) {
				if( c.name != "C" )
					continue;
				var child = c.props[1].toInt();
				var parent = c.props[2].toInt();

				// Maya exports invalid references
				if( ids.get(child) == null || ids.get(parent) == null ) continue;

				var name = c.props[3];

				if( name != null ) {
					var name = name.toString();
					var nc = namedConnect.get(parent);
					if( nc == null ) {
						nc = new Map();
						namedConnect.set(parent, nc);
					}
					nc.set(name, child);
					// don't register as a parent, since the target can also be the child of something else
					if( name == "LookAtProperty" ) continue;
				}

				var c = connect.get(parent);
				if( c == null ) {
					c = [];
					connect.set(parent, c);
				}
				c.push(child);

				if( parent == 0 )
					continue;

				var c = invConnect.get(child);
				if( c == null ) {
					c = [];
					invConnect.set(child, c);
				}
				c.push(parent);
			}
		case "Objects":
			for( c in n.childs )
				ids.set(c.getId(), c);
		default:
		}
	}

	public function getGeometry( name : String = "" ) {
		var geom = null;
		for( g in root.getAll("Objects.Geometry") )
			if( g.hasProp(PString("Geometry::" + name)) ) {
				geom = g;
				break;
			}
		if( geom == null )
			throw "Geometry " + name + " not found";
		return new hxd.fmt.fbx.Geometry(this, geom);
	}

	public function getParent( node : FbxNode, nodeName : String, ?opt : Bool ) {
		var p = getParents(node, nodeName);
		if( p.length > 1 )
			throw node.getName() + " has " + p.length + " " + nodeName + " parents "+[for( o in p ) o.getName()].join(",");
		if( p.length == 0 && !opt )
			throw "Missing " + node.getName() + " " + nodeName + " parent";
		return p[0];
	}

	public function getChild( node : FbxNode, nodeName : String, ?opt : Bool ) {
		var c = getChilds(node, nodeName);
		if( c.length > 1 )
			throw node.getName() + " has " + c.length + " " + nodeName + " childs "+[for( o in c ) o.getName()].join(",");
		if( c.length == 0 && !opt )
			throw "Missing " + node.getName() + " " + nodeName + " child";
		return c[0];
	}

	public function getSpecChild( node : FbxNode, name : String ) {
		var nc = namedConnect.get(node.getId());
		if( nc == null )
			return null;
		var id = nc.get(name);
		if( id == null )
			return null;
		return ids.get(id);
	}

	public function getChilds( node : FbxNode, ?nodeName : String ) {
		var c = connect.get(node.getId());
		var subs = [];
		if( c != null )
			for( id in c ) {
				var n = ids.get(id);
				if( n == null ) throw id + " not found";
				if( nodeName != null && n.name != nodeName ) continue;
				subs.push(n);
			}
		return subs;
	}

	public function getParents( node : FbxNode, ?nodeName : String ) {
		var c = invConnect.get(node.getId());
		var pl = [];
		if( c != null )
			for( id in c ) {
				var n = ids.get(id);
				if( n == null ) throw id + " not found";
				if( nodeName != null && n.name != nodeName ) continue;
				pl.push(n);
			}
		return pl;
	}

	public function getRoot() {
		return root;
	}

	function ignoreMissingObject( id : Int ) {
		var def = defaultModelMatrixes.get(id);
		if( def == null ) {
			def = new DefaultMatrixes();
			def.wasRemoved = -2;
			defaultModelMatrixes.set(id, def);
		}
	}

	function buildHierarchy() {
		// init objects
		var oroot = new TmpObject();
		var objects = new Array<TmpObject>();
		var hobjects = new Map<Int, TmpObject>();

		hobjects.set(0, oroot);
		for( model in getAllModels() ) {
			if( skipObjects.get(model.getName()) )
				continue;
			var mtype = model.getType();
			var isJoint = mtype == "LimbNode" && (!unskinnedJointsAsObjects || !isNullJoint(model));
			var o = new TmpObject();
			o.model = model;
			o.isJoint = isJoint;
			o.isMesh = mtype == "Mesh";
			hobjects.set(model.getId(), o);
			objects.push(o);
		}

		// build hierarchy
		for( o in objects ) {
			var p = getParent(o.model, "Model", true);
			var pid = if( p == null ) 0 else p.getId();
			var op = hobjects.get(pid);
			if( op == null ) op = oroot; // if parent has been removed
			op.childs.push(o);
			o.parent = op;
		}

		inline function getDepth( o : TmpObject ) {
			var k = 0;
			while( o != oroot ) {
				o = o.parent;
				k++;
			}
			return k;
		}

		// look for common skin ancestor
		for( o in objects ) {
			if( !o.isMesh ) continue;
			var g = getChild(o.model, "Geometry");
			var def = getChild(g, "Deformer", true);
			if( def == null ) continue;
			var bones = [for( d in getChilds(def, "Deformer") ) hobjects.get(getChild(d, "Model").getId())];
			if( bones.length == 0 ) continue;


			// first let's go the minimal depth for all bones
			var minDepth = getDepth(bones[0]);
			for( i in 1...bones.length ) {
				var d = getDepth(bones[i]);
				if( d < minDepth ) minDepth = d;
			}
			var out = [];
			for( i in 0...bones.length ) {
				var b = bones[i];
				var n = getDepth(b) - minDepth;
				for( i in 0...n ) {
					b.isJoint = true;
					b = b.parent;
				}
				out.remove(b);
				out.push(b);
			}
			bones = out;

			while( bones.length > 1 ) {
				for( b in bones )
					b.isJoint = true;
				var parents = [];
				for( b in bones ) {
					if( b.parent == oroot || b.parent.isMesh ) continue;
					parents.remove(b.parent);
					parents.push(b.parent);
				}
				bones = parents;
			}
		}

		// propagates joint flags
		var changed = true;
		while( changed ) {
			changed = false;
			for( o in objects ) {
				if( o.isJoint || o.isMesh ) continue;
				if( o.parent.isJoint ) {
					o.isJoint = true;
					changed = true;
					continue;
				}
				var hasJoint = false;
				for( c in o.childs )
					if( c.isJoint ) {
						hasJoint = true;
						break;
					}
				if( hasJoint )
					for( c in o.parent.childs )
						if( c.isJoint ) {
							o.isJoint = true;
							changed = true;
							break;
						}
			}
		}
		return { root : oroot, objects : objects };
	}

	function getObjectCurve( curves : Map < Int, AnimCurve > , model : FbxNode, curveName : String, animName : String ) : AnimCurve {
		var c = curves.get(model.getId());
		if( c != null )
			return c;
		var name = model.getName();
		if( skipObjects.get(name) )
			return null;
		var def = getDefaultMatrixes(model);
		if( def == null )
			return null;
		// if it's a move animation on a terminal unskinned joint, let's skip it
		var isMove = curveName != "Visibility" && curveName != "UV";
		if( def.wasRemoved != null && (isMove || def.wasRemoved == -1) )
			return null;
		// allow not move animations on root model
		if( def.wasRemoved != null && def.wasRemoved != -2 ) {
			// apply it on the skin instead
			model = ids.get(def.wasRemoved);
			name = model.getName();
			c = curves.get(def.wasRemoved);
			def = getDefaultMatrixes(model);
			// todo : change behavior not to remove the mesh but the skin instead!
			if( def == null ) throw "assert";
		}
		if( c == null ) {
			c = new AnimCurve(def, name);
			curves.set(model.getId(), c);
		}
		return c;
	}


	public function mergeModels( modelNames : Array<String> ) {
		if( modelNames.length <= 1 )
			return;
		var models = getAllModels();
		function getModel(name) {
			for( m in models )
				if( m.getName() == name )
					return m;
			throw "Model not found " + name;
			return null;
		}
		var m = getModel(modelNames[0]);
		var geom = new hxd.fmt.fbx.Geometry(this, getChild(m, "Geometry"));
		var def = getChild(geom.getRoot(), "Deformer", true);
		var subDefs = getChilds(def, "Deformer");
		for( i in 1...modelNames.length ) {
			var name = modelNames[i];
			var m2 = getModel(name);
			var geom2 = new hxd.fmt.fbx.Geometry(this, getChild(m2, "Geometry"));
			var vcount = Std.int(geom.getVertices().length / 3);

			skipObjects.set(name, true);

			// merge materials
			var mindex = [];
			var materials = getChilds(m, "Material");
			for( mat in getChilds(m2, "Material") ) {
				var idx = materials.indexOf(mat);
				if( idx < 0 ) {
					idx = materials.length;
					materials.push(mat);
					addLink(m, mat);
				}
				mindex.push(idx);
			}

			// merge geometry
			geom.merge(geom2, mindex);

			// merge skinning
			var def2 = getChild(geom2.getRoot(), "Deformer", true);
			if( def2 != null ) {
				if( def == null ) throw m.getName() + " does not have a deformer but " + name + " has one";
				for( subDef in getChilds(def2, "Deformer") ) {
					var subModel = getChild(subDef, "Model");
					var prevDef = null;
					for( s in subDefs )
						if( getChild(s, "Model") == subModel ) {
							prevDef = s;
							break;
						}

					if( prevDef != null )
						removeLink(subDef, subModel);

					var idx = subDef.get("Indexes", true);
					if( idx == null ) continue;

					if( prevDef == null ) {
						addLink(def, subDef);
						removeLink(def2, subDef);
						subDefs.push(subDef);
						var idx = idx.getInts();
						for( i in 0...idx.length )
							idx[i] += vcount;
					} else {
						var pidx = prevDef.get("Indexes").getInts();
						for( i in idx.getInts() )
							pidx.push(i + vcount);
						var weights = prevDef.get("Weights").getFloats();
						for( w in subDef.get("Weights").getFloats() )
							weights.push(w);
					}
				}
			}
		}
	}

	function addLink( parent : FbxNode, child : FbxNode ) {
		var pid = parent.getId();
		var nid = child.getId();
		connect.get(pid).push(nid);
		invConnect.get(nid).push(pid);
	}

	function removeLink( parent : FbxNode, child : FbxNode ) {
		var pid = parent.getId();
		var nid = child.getId();
		connect.get(pid).remove(nid);
		invConnect.get(nid).remove(pid);
	}

	/**
		Returns an array of names with all animations present in FBX file.
	**/
	public function getAnimationNames() : Array<String> {
		var names = [];
		for ( a in this.root.getAll("Objects.AnimationStack") ) {
			if( getChilds(a, "AnimationLayer").length > 0 )
				names.push(a.getName());
		}
		return names;
	}

	public function loadAnimation( ?animName : String, ?root : FbxNode, ?lib : Library ) : h3d.anim.Animation {
		if( lib != null ) {
			lib.defaultModelMatrixes = defaultModelMatrixes;
			return lib.loadAnimation(animName);
		}
		if( root != null ) {
			var l = new Library(fileName);
			l.normalizeScaleOrient = normalizeScaleOrient;
			l.load(root);
			if( leftHand ) l.leftHandConvert();
			l.defaultModelMatrixes = defaultModelMatrixes;
			return l.loadAnimation(animName);
		}
		var defNode = null;
		var animNodes = [];
		for( a in this.root.getAll("Objects.AnimationStack") )
			if( animName == null || a.getName()	== animName ) {
				for( n in getChilds(a, "AnimationLayer") ) {
					defNode = n;
					if( getChilds(n,"AnimationCurveNode").length > 0 )
						animNodes.push(n);
				}
			}
		var animNode = switch( animNodes.length ) {
		case 0:
			defNode;
		case 1:
			animNodes[0];
		default:
			trace("Multiple animation layers curves are currently not supported");
			animNodes[0];
		}

		if( animNode == null ) {
			if( animName != null )
				throw "Animation not found " + animName;
			if( uvAnims == null )
				return null;
		}

		if( animName == null ) animName = getParent(animNode,"AnimationStack").getName();

		var curves = new Map();
		var P0 = new Point();
		var P1 = new Point(1, 1, 1);
		var F = Math.PI / 180;
		var allTimes = new Map();

		if( animNode != null ) for( cn in getChilds(animNode, "AnimationCurveNode") ) {
			var model = getParent(cn, "Model", true);
			if( model == null ) {
				switch( cn.getName() ) {
				case "Roll", "FieldOfView":
					// the parent is not a Model but a NodeAttribute
					var nattr = getParent(cn, "NodeAttribute", true);
					model = nattr == null ? null : getParent(nattr, "Model", true);
					if( model == null ) continue;
				default:
					continue; //morph support
				}
			}

			var c = getObjectCurve(curves, model, cn.getName(), animName);
			if( c == null )
				continue;

			var dataCurves = getChilds(cn, "AnimationCurve");
			if( dataCurves.length == 0 ) continue;

			var cname = cn.getName();
			// collect all the timestamps
			var times = dataCurves[0].get("KeyTime").getFloats();
			for( i in 0...times.length ) {
				var t = times[i];
				// fix rounding error
				if( t % 100 != 0 ) {
					t += 100 - (t % 100);
					times[i] = t;
				}
				// this should give significant-enough key
				var it = Std.int(t / 200000);
				allTimes.set(it, t);
			}

			// handle special curves
			if( dataCurves.length != 3 ) {
				var values = dataCurves[0].get("KeyValueFloat").getFloats();
				switch( cname ) {
				case "Visibility":
					if( !roundValues(values, 1) )
						continue;
					c.a = {
						v : values,
						t : times,
					};
					continue;
				case "Roll":
					if( !roundValues(values, 0) )
						continue;
					c.roll = {
						v : values,
						t : times,
					};
					continue;
				case "FieldOfView":
					var ratio = 16/9, fov = 45.;
					for( p in getChild(model, "NodeAttribute").getAll("Properties70.P") ) {
						switch( p.props[0].toString() ) {
						case "FilmAspectRatio": ratio = p.props[4].toFloat();
						case "FieldOfView": fov = p.props[4].toFloat();
						default:
						}
					}
					inline function fovXtoY(v:Float) {
						return 2 * Math.atan( Math.tan(v * 0.5 * Math.PI / 180) / ratio ) * 180 / Math.PI;
					}
					for( i in 0...values.length )
						values[i] = fovXtoY(values[i]);
					if( !roundValues(values, fovXtoY(fov)) )
						continue;
					c.fov = {
						v : values,
						t : times,
					};
					continue;
				default:
				}
			}
			// handle TRS curves
			var data = {
				x : null,
				y : null,
				z : null,
				t : times,
			};

			var curves = namedConnect.get(cn.getId());
			for( cname in curves.keys() ) {
				var values = ids.get(curves.get(cname)).get("KeyValueFloat").getFloats();
				switch( cname ) {
				case "d|X": data.x = values;
				case "d|Y": data.y = values;
				case "d|Z": data.z = values;
				default:
					trace("Unsupported key name "+cname);
				}
			}

			// this can happen when resampling anims due to rounding errors, let's ignore it for now
			//if( data.y.length != times.length || data.z.length != times.length )
			//	throw "Unsynchronized curve components on " + model.getName()+"."+cname+" (" + data.x.length + "/" + data.y.length + "/" + data.z.length + ")";
			// optimize empty animations out
			var M = 1.0;
			var def = switch( cname ) {
			case "T":
				if( c.def.trans == null ) P0 else c.def.trans;
			case "R":
				M = F;
				if( c.def.rotate == null && c.def.preRot == null ) P0 else
				if( c.def.rotate == null ) c.def.preRot else
				if( c.def.preRot == null ) c.def.rotate else
				{
					var q = new h3d.Quat(), q2 = new h3d.Quat();
					q2.initRotation(c.def.preRot.x, c.def.preRot.y, c.def.preRot.z);
					q.initRotation(c.def.rotate.x, c.def.rotate.y, c.def.rotate.z);
					q.multiply(q2,q);
					q.toEuler().toPoint();
				}
			case "S":
				if( c.def.scale == null ) P1 else c.def.scale;
			default:
				trace("Unknown curve " + model.getName()+"."+cname);
				continue;
			}
			var hasValue = false;
			if( data.x != null && roundValues(data.x, def.x, M) )
				hasValue = true;
			if( data.y != null && roundValues(data.y, def.y, M) )
				hasValue = true;
			if( data.z != null && roundValues(data.z, def.z, M) )
				hasValue = true;
			// no meaningful value found
			if( !hasValue )
				continue;
			var keyCount = 0;
			if( data.x != null ) keyCount = data.x.length;
			if( data.y != null ) keyCount = data.y.length;
			if( data.z != null ) keyCount = data.z.length;
			if( data.x == null ) data.x = [for( i in 0...keyCount ) def.x];
			if( data.y == null ) data.y = [for( i in 0...keyCount ) def.y];
			if( data.z == null ) data.z = [for( i in 0...keyCount ) def.z];
			switch( cname ) {
			case "T": c.t = data;
			case "R": c.r = data;
			case "S": c.s = data;
			default: throw "assert";
			}
		}

		// process UVs
		if( uvAnims != null ) {
			var modelByName = new Map();
			for( obj in getAllModels() )
				modelByName.set(obj.getName(), obj);
			for( obj in uvAnims.keys() ) {
				var frames = uvAnims.get(obj);
				var model = modelByName.get(obj);
				if( model == null ) throw "Missing model '" + obj + "' required by UV animation";
				var c = getObjectCurve(curves, model, "UV", animName);
				if( c == null ) continue;
				c.uv = frames;
				for( f in frames )
					allTimes.set(Std.int(f.t / 200000), f.t);
			}
		}

		var allTimes = [for( a in allTimes ) a];

		// no animation curve was found
		if( allTimes.length == 0 )
			return null;

		allTimes.sort(sortDistinctFloats);
		var maxTime = allTimes[allTimes.length - 1];
		var minDT = maxTime;
		var curT = allTimes[0];
		for( i in 1...allTimes.length ) {
			var t = allTimes[i];
			var dt = t - curT;
			if( dt < minDT ) minDT = dt;
			curT = t;
		}
		var numFrames = maxTime == 0 ? 1 : 1 + Std.int((maxTime - allTimes[0]) / minDT);
		var sampling = 15.0 / (minDT / 3079077200); // this is the DT value we get from Max when using 15 FPS export

		// if we have some holes in our timeline, pad them
		if( allTimes.length < numFrames ) {
			var t = allTimes[0];
			while( t < maxTime ) {
				if( allTimes.indexOf(t) < 0 )
					allTimes.push(t);
				t += minDT;
			}
			allTimes.sort(Reflect.compare);
			if( allTimes.length > numFrames ) throw 'Animation $animName($fileName) is not baked on a fixed framerate (detected ${Std.int(sampling)})';
			if( allTimes.length < numFrames ) throw "assert";
		}

		var anim = new h3d.anim.LinearAnimation(animName, numFrames, sampling);
		var q = new h3d.Quat(), q2 = new h3d.Quat();

		var sortedCurves = [for( c in curves ) c];
		function curveName(c) {
			return c.roll != null ? "roll" : c.fov != null ? "fov" : c.uv != null ? "uv" : "position";
		}
		sortedCurves.sort(function(c1, c2) {
			var r = Reflect.compare(c1.object, c2.object);
			if( r != 0 ) return r;
			return Reflect.compare(curveName(c1), curveName(c2));
		});
		for( c in sortedCurves ) {
			var numFrames = numFrames;
			var sameData = true;
			if( c.t == null && c.r == null && c.s == null && c.a == null && c.uv == null && c.roll == null && c.fov == null )
				numFrames = 1;
			else {
				if( sameData )
					sameData = checkData(c.t);
				if( sameData )
					sameData = checkData(c.r);
				if( sameData )
					sameData = checkData(c.s);
			}
			var frames = new haxe.ds.Vector(sameData ? 1 : numFrames);
			var alpha = c.a == null ? null : new haxe.ds.Vector(numFrames);
			var uvs = c.uv == null ? null : new haxe.ds.Vector(numFrames * 2);
			var roll = c.roll == null ? null : new haxe.ds.Vector(numFrames);
			var fov = c.fov == null ? null : new haxe.ds.Vector(numFrames);
			// skip empty curves
			if( frames == null && alpha == null && uvs == null && roll == null && fov == null )
				continue;
			var ctx = c.t == null ? null : c.t.x;
			var cty = c.t == null ? null : c.t.y;
			var ctz = c.t == null ? null : c.t.z;
			var ctt = c.t == null ? [-1.] : c.t.t;
			var crx = c.r == null ? null : c.r.x;
			var cry = c.r == null ? null : c.r.y;
			var crz = c.r == null ? null : c.r.z;
			var crt = c.r == null ? [-1.] : c.r.t;
			var csx = c.s == null ? null : c.s.x;
			var csy = c.s == null ? null : c.s.y;
			var csz = c.s == null ? null : c.s.z;
			var cst = c.s == null ? [ -1.] : c.s.t;
			var cav = c.a == null ? null : c.a.v;
			var cat = c.a == null ? null : c.a.t;
			var cuv = c.uv;
			var def = c.def;
			var tp = 0, rp = 0, sp = 0, ap = 0, uvp = 0, fovp = 0, rollp = 0;
			var curFrame = null;
			for( f in 0...numFrames ) {
				var changed = curFrame == null;
				if( allTimes[f] == ctt[tp] ) {
					changed = true;
					tp++;
				}
				if( allTimes[f] == crt[rp] ) {
					changed = true;
					rp++;
				}
				if( allTimes[f] == cst[sp] ) {
					changed = true;
					sp++;
				}
				if( changed ) {
					var f = new h3d.anim.LinearAnimation.LinearFrame();
					if( c.s == null || sp == 0 ) {
						if( def.scale != null ) {
							f.sx = def.scale.x;
							f.sy = def.scale.y;
							f.sz = def.scale.z;
						} else {
							f.sx = 1;
							f.sy = 1;
							f.sz = 1;
						}
					} else {
						f.sx = csx[sp - 1];
						f.sy = csy[sp - 1];
						f.sz = csz[sp - 1];
					}

					if( c.r == null || rp == 0 ) {
						if( def.rotate != null ) {
							q.initRotation(def.rotate.x, def.rotate.y, def.rotate.z);
						} else
							q.identity();
					} else
						q.initRotation(crx[rp-1], cry[rp-1], crz[rp-1]);

					if( def.preRot != null ) {
						q2.initRotation(def.preRot.x, def.preRot.y, def.preRot.z);
						q.multiply(q2,q);
					}

					f.qx = q.x;
					f.qy = q.y;
					f.qz = q.z;
					f.qw = q.w;

					if( c.t == null || tp == 0 ) {
						if( def.trans != null ) {
							f.tx = def.trans.x;
							f.ty = def.trans.y;
							f.tz = def.trans.z;
						} else {
							f.tx = 0;
							f.ty = 0;
							f.tz = 0;
						}
					} else {
						f.tx = ctx[tp - 1];
						f.ty = cty[tp - 1];
						f.tz = ctz[tp - 1];
					}

					if( leftHand ) {
						f.tx = -f.tx;
						f.qy = -f.qy;
						f.qz = -f.qz;
					}

					curFrame = f;
				}
				if( frames != null && f < frames.length )
					frames[f] = curFrame;
				if( alpha != null ) {
					if( allTimes[f] == cat[ap] )
						ap++;
					alpha[f] = cav[ap - 1];
				}
				if( uvs != null ) {
					if( uvp < cuv.length && allTimes[f] == cuv[uvp].t )
						uvp++;
					uvs[f<<1] = cuv[uvp - 1].u;
					uvs[(f<<1)|1] = cuv[uvp - 1].v;
				}
				if( roll != null ) {
					if( allTimes[f] == c.roll.t[rollp] )
						rollp++;
					roll[f] = c.roll.v[rollp - 1];
				}
				if( fov != null ) {
					if( allTimes[f] == c.fov.t[fovp] )
						fovp++;
					fov[f] = c.fov.v[fovp - 1];
				}
			}

			var objectName = c.object;
			var reg = ~/_*-*LOD0/;
			objectName = reg.replace(objectName, '');

			if( frames != null ) {
				var hasTrans = c.t != null;
				var hasRot = c.r != null || def.rotate != null || def.preRot != null;
				var hasScale = c.s != null || def.scale != null;
				// force position for objects unless it's default to skin
				if( !hasTrans && def.transPos == null )
					hasTrans = true;
				anim.addCurve(objectName, frames, hasTrans, hasRot, hasScale);
			}
			if( alpha != null )
				anim.addAlphaCurve(objectName, alpha);
			if( uvs != null )
				anim.addUVCurve(objectName, uvs);
			if( roll != null )
				anim.addPropCurve(objectName, "Roll", roll);
			if( fov != null )
				anim.addPropCurve(objectName, "FOVY", fov);
		}
		return anim;
	}

	function isNullJoint( model : FbxNode ) {
		if( getParents(model, "Deformer").length > 0 )
			return false;
		var parent = getParent(model, "Model", true);
		if( parent == null )
			return true;
		var t = parent.getType();
		if( t == "LimbNode" || t == "Root" )
			return false;
		return true;
	}

	function getModelPath( model : FbxNode ) {
		var parent = getParent(model, "Model", true);
		var name = model.getName();
		if( parent == null )
			return name;
		return getModelPath(parent) + "." + name;
	}

	function autoMerge() {
		// if we have multiple deformers on the same joint, let's merge the geometries
		var toMerge = [], mergeGroups = new Map<Int,Array<FbxNode>>();
		for( model in getAllModels() ) {
			if( skipObjects.get(model.getName()) )
				continue;
			var mtype = model.getType();
			var isJoint = mtype == "LimbNode" && (!unskinnedJointsAsObjects || !isNullJoint(model));
			if( !isJoint ) continue;
			var deformers = getParents(model, "Deformer");
			if( deformers.length <= 1 ) continue;
			var group = [];
			for( d in deformers ) {
				var def = getParent(d, "Deformer");
				if( def == null ) continue;
				var geom = getParent(def, "Geometry");
				if( geom == null ) continue;
				var model2 = getParent(geom, "Model");
				if( model2 == null ) continue;

				var id = model2.getId();
				var g = mergeGroups.get(id);
				if( g != null ) {
					for( g in g ) {
						group.remove(g);
						group.push(g);
					}
					toMerge.remove(g);
				}
				group.remove(model2);
				group.push(model2);
				mergeGroups.set(id, group);
			}
			toMerge.push(group);
		}
		for( group in toMerge ) {
			group.sort(function(m1, m2) return Reflect.compare(m1.getName(), m2.getName()));
			for( g in toMerge )
				if( g != group ) {
					var found = false;
					for( m in group )
						if( g.remove(m) )
							found = true;
					if( found )
						g.push(group[0]);
				}
			mergeModels([for( g in group ) g.getName()]);
		}
	}

	function keepJoint( j : h3d.anim.Skin.Joint ) : Bool {
		if( !optimizeSkin || keepJoints.get(j.name) )
			return true;
		// remove these unskinned terminal bones if they are not named in a special manner
		if( ~/^Bip00[0-9] /.match(j.name) || ~/^Bone[0-9][0-9][0-9]$/.match(j.name) )
			return false;
		return true;
	}

	function createSkin( hskins : Map<Int,h3d.anim.Skin>, hgeom : Map<Int,{
		function vertexCount():Int; function setSkin(s:h3d.anim.Skin):Void;
	}>, rootJoints : Array<h3d.anim.Skin.Joint> ) {
		var allJoints = [];
		function collectJoints(j:h3d.anim.Skin.Joint) {
			// collect subs first (allow easy removal of terminal unskinned joints)
			for( j in j.subs )
				collectJoints(cast j);
			allJoints.push(j);
		}
		for( j in rootJoints )
			collectJoints(j);
		var skin = null;
		var geomTrans = null;
		var iterJoints = allJoints.copy();
		for( j in iterJoints ) {
			var jModel = ids.get(j.index);
			var subDef = getParent(jModel, "Deformer", true);
			var defMat = defaultModelMatrixes.get(jModel.getId());
			j.defMat = defMat.toMatrix(leftHand);

			if( subDef == null ) {
				// if we have skinned subs, we need to keep in joint hierarchy
				if( j.subs.length > 0 || keepJoint(j) )
					continue;
				// otherwise we're an ending bone, we can safely be removed
				if( j.parent == null )
					rootJoints.remove(j);
				else
					j.parent.subs.remove(j);
				allJoints.remove(j);
				// ignore key frames for this joint
				defMat.wasRemoved = -1;
				continue;
			}
			// create skin
			if( skin == null ) {
				var def = getParent(subDef, "Deformer");
				skin = hskins.get(def.getId());
				// shared skin between same instances
				if( skin != null )
					return skin;
				var geom = hgeom.get(getParent(def, "Geometry").getId());
				skin = new h3d.anim.Skin(null, geom.vertexCount(), fourBonesByVertex ? 4 : 3);
				geom.setSkin(skin);
				hskins.set(def.getId(), skin);
			}
			j.transPos = defMat.transPos;

			var weights = subDef.getAll("Weights");
			if( weights.length > 0 ) {
				var weights = weights[0].getFloats();
				var vertex = subDef.get("Indexes").getInts();
				for( i in 0...vertex.length ) {
					var w = weights[i];
					if( w < 0.01 )
						continue;
					skin.addInfluence(vertex[i], j, w);
				}
			}
		}
		if( skin == null )
			throw "No joint is skinned ("+[for( j in iterJoints ) j.name].join(",")+")";
		allJoints.reverse();
		for( i in 0...allJoints.length )
			allJoints[i].index = i;
		skin.setJoints(allJoints, rootJoints);
		skin.initWeights();
		return skin;
	}

	function updateDefaultMatrix( model : FbxNode, d : DefaultMatrixes ) {
		// default matrix should be skinning position (not frame 0 objects position)
		var subDef = getParent(model, "Deformer", true);
		if( subDef == null )
			return; // exporting without model will not export Deformer :'(

		var transPos = h3d.Matrix.L(subDef.get("Transform").getFloats());
		if( leftHand ) DefaultMatrixes.rightHandToLeft(transPos);
		d.transPos = transPos;

		/*
			This code was meant to reconstruct the default matrix,
			not based on the first animation frame but based on the
			model bind pose.

			It seems works correctly although in Maya it does not seem
			possible to reconstruct exactly the bind pose rotation
			(have to set it to null manualy)

			However it is a bit complex and potentially error prone.
			It also gives slighly different results in terms of translation
			(between reconstructed bind pose and first animation frame)
			that forces some extra position data in animation because of the
			small delta.

			I prefer to disable for now, it could still be useful if having
			some animations with a constant translation that is only
			set on first animation frame - this will be removed from animation data
			instead of kept for overriding bind pose.
		*/

		/*
		var m = new h3d.Matrix();
		var parent = getParent(model, "Model", true);
		m.identity();
		while( parent != null ) {
			var mp = getDefaultMatrixes(parent);
			if( mp.transPos != null ) {
				var inv = new h3d.Matrix();
				inv.initInverse(mp.transPos);
				m.multiply(m, inv);
				break;
			}
			if( isMaya ) break;
			m.multiply(m, mp.toMatrix(leftHand));
			parent = getParent(parent, "Model", true);
		}
		m.multiply(m, transPos);
		m.invert();

		// we have  d.toMatrix(leftHand) == m  (in skin position only)
		// revert m to feed default matrix
		if( leftHand ) DefaultMatrixes.rightHandToLeft(m); // undo LH/RH transform

		var trans = m.getPosition().toPoint();
		var tlen = trans.length();
		var dist = d.trans == null ? tlen : d.trans.sub(trans).length();
		if( dist > 1e-2 )
			d.trans = tlen < 1e-3 ? null : trans;

		var q = new h3d.Quat();
		q.initRotateMatrix(m);

		var rot = q.toEuler().toPoint();
		if( hxd.Math.abs(rot.x) < 1e-4 ) rot.x = 0;
		if( hxd.Math.abs(rot.y) < 1e-4 ) rot.y = 0;
		if( hxd.Math.abs(rot.z) < 1e-4 ) rot.z = 0;

		var rlen = rot.length();
		var dist = d.rotate == null ? rlen : d.rotate.sub(rot).length();
		if( dist > 1e-3 )
			d.rotate = rlen < 1e-3 ? null : rot;
		if( isMaya )
			d.rotate = null;
		*/
	}

	function getDefaultMatrixes( model : FbxNode ) {
		var id = model.getId();
		var d = defaultModelMatrixes.get(id);
		if( d != null )
			return d;
		d = new DefaultMatrixes();
		var F = Math.PI / 180;
		for( p in model.getAll("Properties70.P") )
			switch( p.props[0].toString() ) {
			case "GeometricTranslation":
				// handle in Geometry directly
			case "PreRotation":
				d.preRot = new Point(round(p.props[4].toFloat() * F), round(p.props[5].toFloat() * F), round(p.props[6].toFloat() * F));
				if( d.preRot.x == 0 && d.preRot.y == 0 && d.preRot.z == 0 )
					d.preRot = null;
			case "Lcl Rotation":
				d.rotate = new Point(round(p.props[4].toFloat() * F), round(p.props[5].toFloat() * F), round(p.props[6].toFloat() * F));
				if( d.rotate.x == 0 && d.rotate.y == 0 && d.rotate.z == 0 )
					d.rotate = null;
			case "Lcl Translation":
				d.trans = new Point(round(p.props[4].toFloat()), round(p.props[5].toFloat()), round(p.props[6].toFloat()));
				if( d.trans.x == 0 && d.trans.y == 0 && d.trans.z == 0 )
					d.trans = null;
			case "Lcl Scaling":
				d.scale = new Point(round(p.props[4].toFloat()), round(p.props[5].toFloat()), round(p.props[6].toFloat()));
				if( d.scale.x == 1 && d.scale.y == 1 && d.scale.z == 1 )
					d.scale = null;
			default:
			}
		if( model.getType() == "LimbNode" )
			updateDefaultMatrix(model, d);

		defaultModelMatrixes.set(id, d);
		return d;
	}


	override function getColliderModelMatrix( colliderModel : Model, convexHulls : Bool ) {
		if( !legacySkinImport )
			return super.getColliderModelMatrix(colliderModel, convexHulls);
		if( convexHulls )
			return colliderModel.position.toMatrix();
		return colliderModel.skin != null && colliderModel.skin.joints.length > 0 ? colliderModel.skin.joints[0].position.toMatrix() : colliderModel.position.toMatrix();
	}

	function buildTangents( geom : hxd.fmt.fbx.Geometry ) {
		var verts = geom.getVertices();
		var normals = geom.getNormals();
		var uvs = geom.getUVs();
		var index = geom.getIndexes();

		if ( index.vidx.length > 0 && uvs[0] == null )
			throw "Need UVs to build tangents" + (fileName != null ? ' in ${fileName}' : '');

		var buffer = [];
		for( i in 0...index.vidx.length ) {
			var vidx = index.vidx[i];
			buffer.push(verts[vidx*3]);
			buffer.push(verts[vidx*3+1]);
			buffer.push(verts[vidx*3+2]);

			buffer.push(normals[i*3]);
			buffer.push(normals[i*3+1]);
			buffer.push(normals[i*3+2]);
			var uidx = uvs[0].index[i];

			buffer.push(uvs[0].values[uidx*2]);
			buffer.push(uvs[0].values[uidx*2+1]);
		}
		return computeTangents(buffer, index.vidx.length);
	}

	function buildGeom( geom : hxd.fmt.fbx.Geometry, skin : h3d.anim.Skin, dataOut : haxe.io.BytesOutput, genTangents : Bool, decimationFactor : Float = 0.0 ) : hxd.fmt.Library.BuiltGeometry {
		var g = new Geometry();

		var verts = geom.getVertices();
		var normals = geom.getNormals();
		var uvs = geom.getUVs();
		if( maxUVs > 0 && uvs.length > maxUVs )
			uvs = uvs.slice(0, maxUVs);
		var colors = noColor ? null : geom.getColors();
		var mats = geom.getMaterials();
		var index = geom.getPolygons();

		// remove empty color data
		if( colors != null ) {
			var hasData = false;
			for( v in colors.values )
				if( v < 0.99 ) {
					hasData = true;
					break;
				}
			if( !hasData )
				colors = null;
		}

		// generate tangents
		var tangents = genTangents ? buildTangents(geom) : null;

		inline function getPrec(n) {
			var p = lowPrecConfig == null ? null : lowPrecConfig.get(n);
			if( p == null ) p = F32;
			return p;
		}
		var ppos = getPrec("position");
		var pnormal = getPrec("normal");
		var pcolor = getPrec("color");
		var puv = getPrec("uv");
		var pweight = getPrec("weights");

		// build format
		var format = [];
		inline function addFormat(name,type,prec) {
			format.push(new hxd.BufferFormat.BufferInput(name,type,prec));
		}
		addFormat("position", DVec3, ppos);
		if( normals != null )
			addFormat("normal", DVec3, pnormal);
		if( tangents != null )
			addFormat("tangent", DVec3, pnormal);
		for( i in 0...uvs.length )
			addFormat("uv"+(i == 0 ? "" : ""+(i+1)), DVec2, puv);
		if( colors != null )
			addFormat("color", DVec3, pcolor);

		if( skin != null ) {
			if(fourBonesByVertex)
				g.props = [FourBonesByVertex];
			addFormat("weights", DVec3, pweight);  // Only 3 weights are necessary even in fourBonesByVertex since they sum-up to 1
			format.push(new GeometryFormat("indexes", DBytes4));
		}

		if( generateNormals )
			addFormat("logicNormal", DVec3, pnormal);
		g.vertexFormat = hxd.BufferFormat.make(format);
		g.vertexCount = 0;

		// build geometry
		var gm = geom.getGeomMatrix();
		var vbuf = new hxd.FloatBuffer();
		var ibufs = [];

		if( skin != null && skin.isSplit() ) {
			for( _ in skin.splitJoints )
				ibufs.push([]);
		}

		var shapes = geom.getRoot().getAll("Shape");
		var shapeIndexes = []; // Indexes of vertex used in blendshapes
		var remappedShapes = [];
		for ( sIdx => s in shapes ) {
			shapeIndexes.push(s.get("Indexes").getInts());
			remappedShapes.push([]);
			for (i in 0...shapeIndexes[sIdx].length)
				remappedShapes[remappedShapes.length - 1].push([]);
		}

		g.bounds = new h3d.col.Bounds();
		var stride = g.vertexFormat.stride;
		var tmpBuf = new hxd.impl.TypedArray.Float32Array(stride);
		var vertexRemap = new Array<Int>();
		var count = 0, matPos = 0, stri = 0;
		var lookup = new Map();
		var tmp = new h3d.col.Point();
		for( pos in 0...index.length ) {
			var i = index[pos];
			count++;
			if( i >= 0 )
				continue;
			index[pos] = -i - 1;
			var start = pos - count + 1;
			for( n in 0...count ) {
				var k = n + start;
				var vidx = index[k];
				var p = 0;

				var x = verts[vidx * 3];
				var y = verts[vidx * 3 + 1];
				var z = verts[vidx * 3 + 2];
				if( gm != null ) {
					tmp.set(x, y, z);
					tmp.transform(gm);
					x = tmp.x;
					y = tmp.y;
					z = tmp.z;
				}
				tmpBuf[p++] = x;
				tmpBuf[p++] = y;
				tmpBuf[p++] = z;
				g.bounds.addPos(x, y, z);

				if( normals != null ) {
					var nx = normals[k * 3];
					var ny = normals[k * 3 + 1];
					var nz = normals[k * 3 + 2];
					tmpBuf[p++] = nx;
					tmpBuf[p++] = ny;
					tmpBuf[p++] = nz;
				}

				if( tangents != null ) {
					tmpBuf[p++] = round(tangents[k * 4]);
					tmpBuf[p++] = round(tangents[k * 4 + 1]);
					tmpBuf[p++] = round(tangents[k * 4 + 2]);
					if( tangents[k*4+3] < 0 ) {
						tmpBuf[p-3] *= 0.5;
						tmpBuf[p-2] *= 0.5;
						tmpBuf[p-1] *= 0.5;
					}
				}

				for( tuvs in uvs ) {
					var iuv = tuvs.index[k];
					tmpBuf[p++] = tuvs.values[iuv * 2];
					tmpBuf[p++] = 1 - tuvs.values[iuv * 2 + 1];
				}

				if( colors != null ) {
					var icol = colors.index[k];
					tmpBuf[p++] = colors.values[icol * 4];
					tmpBuf[p++] = colors.values[icol * 4 + 1];
					tmpBuf[p++] = colors.values[icol * 4 + 2];
				}

				if( skin != null ) {
					var k = vidx * skin.bonesPerVertex;
					var idx = 0;
					if(!(skin.bonesPerVertex == 3 || skin.bonesPerVertex == 4)) throw "assert";
					for( i in 0...3 )  // Only 3 weights are necessary even in fourBonesByVertex since they sum-up to 1
						tmpBuf[p++] = skin.vertexWeights[k + i];
					for( i in 0...skin.bonesPerVertex )
						idx = (skin.vertexJoints[k + i] << (8*i)) | idx;
					tmpBuf[p++] = int32tof(idx);
				}

				if( generateNormals ) {
					tmpBuf[p++] = 0;
					tmpBuf[p++] = 0;
					tmpBuf[p++] = 0;
				}

				var total = 0.;
				for( i in 0...stride )
					total += tmpBuf[i];
				var itotal = Std.int((total * 100) % 0x0FFFFFFF);

				// look if the vertex already exists
				var found : Null<Int> = null;
				var vids = lookup.get(itotal);
				if( vids == null ) {
					vids = [];
					lookup.set(itotal, vids);
				}
				var inBlendShape = false;
				for ( s in shapeIndexes ) {
					if ( s.contains(vidx) ) {
						inBlendShape = true;
						break;
					}
				}
				if ( !inBlendShape ) { // vertices referenced by blend shapes can't be merged
					for( vid in vids ) {
						var same = true;
						var p = vid * stride;
						for( i in 0...stride )
							if( vbuf[p++] != tmpBuf[i] ) {
								same = false;
								break;
							}
						if( same ) {
							found = vid;
							break;
						}
					}
				}
				if( found == null ) {
					found = g.vertexCount;
					g.vertexCount++;
					for( i in 0...stride )
						vbuf.push(tmpBuf[i]);
					vids.push(found);
				}

				vertexRemap.push(found);

				for ( s in 0...shapeIndexes.length ) {
					for (idx in 0...shapeIndexes[s].length) {
						if (shapeIndexes[s][idx] == vidx) {
							remappedShapes[s][idx].push(found);
						}
					}
				}
			}

			// by-skin-group index
			if( skin != null && skin.isSplit() ) {
				for( n in 0...count - 2 ) {
					var idx = ibufs[skin.triangleGroups[stri++]];
					idx.push(vertexRemap[start + n]);
					idx.push(vertexRemap[start + count - 1]);
					idx.push(vertexRemap[start + n + 1]);
				}
			}
			// by-material index
			else {
				var mid;
				if( mats == null )
					mid = 0;
				else {
					mid = midsSortRemap != null ? midsSortRemap.get(mats[matPos]) : mats[matPos];
					if( mats.length > 1 ) matPos++;
				}
				var idx = ibufs[mid];
				if( idx == null ) {
					idx = [];
					ibufs[mid] = idx;
				}
				for( n in 0...count - 2 ) {
					idx.push(vertexRemap[start + n]);
					idx.push(vertexRemap[start + count - 1]);
					idx.push(vertexRemap[start + n + 1]);
				}
			}

			index[pos] = i; // restore
			count = 0;
		}

		if( generateNormals )
			updateNormals(g,vbuf,ibufs);

		if ( optimizeMesh || decimationFactor > 0.0 ) {
			vbuf = optimizeGeometry(g, vbuf, ibufs, decimationFactor);
			if( vbuf == null )
				return null;
		}

		// write data
		var colVBuf = writeVertices(g, vbuf);
		var matMap = writeIndexes(g, ibufs);

		if( skin != null && skin.isSplit() )
			matMap = null;

		for ( i in 0...shapes.length ) {
			var remapped = remappedShapes[i];
			var s = shapes[i];
			var shape = new BlendShape();
			shape.name = s.props != null && s.props.length > 0 ? s.props[0].toString() : s.name;
			shape.geom = -1;
			var indexes = s.get("Indexes").getFloats();
			var verts = s.get("Vertices").getFloats();
			var normals = s.get("Normals").getFloats();
			var uvs = s.get("UVs", true)?.getFloats();
			var colors = s.get("Colors", true)?.getFloats();
			format = [];
			addFormat("position", DVec3, ppos);
			if( normals != null )
				addFormat("normal", DVec3, pnormal);
			if( tangents != null )
				addFormat("tangent", DVec3, pnormal);
			if( uvs != null )
				addFormat("uv", DVec2, puv);
			if( colors != null )
				addFormat("color", DVec3, pcolor);
			shape.indexCount = remapped.length;
			shape.vertexCount = indexes.length;
			shape.vertexFormat = hxd.BufferFormat.make(format);
			shape.vertexPosition = dataOut.length;

			var vbuf = new hxd.FloatBuffer();
			for ( i in 0...shape.vertexCount ) {
				vbuf.push(verts[i * 3]);
				vbuf.push(verts[i * 3 + 1]);
				vbuf.push(verts[i * 3 + 2]);
				if ( normals != null ) {
					vbuf.push(normals[i * 3]);
					vbuf.push(normals[i * 3 + 1]);
					vbuf.push(normals[i * 3 + 2]);
				}
				if ( uvs != null ) {
					vbuf.push(uvs[i * 2]);
					vbuf.push(uvs[i * 2 + 1]);
				}
				if ( colors != null ) {
					vbuf.push(colors[i * 3]);
					vbuf.push(colors[i * 3 + 1]);
					vbuf.push(colors[i * 3 + 1]);
				}
			}
			if( lowPrecConfig == null ) {
				for( i in 0...vbuf.length )
					writeFloat(dataOut, vbuf[i]);
			} else {
				for( index in 0...Std.int(vbuf.length / stride) ) {
					var i = index * stride;
					writePrec(dataOut, vbuf[i++], ppos);
					writePrec(dataOut, vbuf[i++], ppos);
					writePrec(dataOut, vbuf[i++], ppos);
					flushPrec(dataOut, ppos,3);
					if( normals != null ) {
						writePrec(dataOut, vbuf[i++], pnormal);
						writePrec(dataOut, vbuf[i++], pnormal);
						writePrec(dataOut, vbuf[i++], pnormal);
						flushPrec(dataOut, pnormal,3);
					}
					if( tangents != null ) {
						writePrec(dataOut, vbuf[i++], pnormal);
						writePrec(dataOut, vbuf[i++], pnormal);
						writePrec(dataOut, vbuf[i++], pnormal);
						flushPrec(dataOut, pnormal,3);
					}
					for( k in 0...uvs.length ) {
						writePrec(dataOut, vbuf[i++], puv);
						writePrec(dataOut, vbuf[i++], puv);
						flushPrec(dataOut, puv,2);
					}
					if( colors != null ) {
						writePrec(dataOut, vbuf[i++], pcolor);
						writePrec(dataOut, vbuf[i++], pcolor);
						writePrec(dataOut, vbuf[i++], pcolor);
						flushPrec(dataOut, pcolor,3);
					}
					if( i != (index + 1) * stride )
						throw "assert";
				}
			}

			shape.remapPosition = dataOut.length;
			for ( i in 0...remapped.length ) {
				for (j in 0...remapped[i].length) {
					var toWrite = remapped[i][j];

					// We don't support models vertex count > 2^32 - 1 because we use
					// the 32th bit for a flag to indicate that it is the last index
					// affected by this offset
					if (toWrite > Math.pow(2, 32) - 1)
						throw ("Not supported, too much vertex");

					if (j == remapped[i].length -1)
						toWrite = toWrite | (1 << 31);

					dataOut.writeInt32(toWrite);
				}
			}
			d.shapes.push(shape);
		}
		return { g : g, materials : matMap, vbuf : colVBuf, ibufs : ibufs };
	}

	function addModels(includeGeometry) {

		var root = buildHierarchy().root;
		var objects = [], joints = [], skins = [], foundSkin : Array<TmpObject> = null;

		function indexRec( t : TmpObject ) {
			if (t.isJoint) {
				joints.push(t);
			} else {
				var isSkin = false;
				if( foundSkin == null ) {
					for( c in t.childs )
						if( c.isJoint ) {
							isSkin = true;
							break;
						}
				} else
					isSkin = foundSkin.indexOf(t) >= 0;
				if( isSkin ) {
					skins.push(t);
				} else
					objects.push(t);
			}
			for( c in t.childs )
				indexRec(c);
		}
		indexRec(root);

		// create joints
		for( o in joints ) {
			if( o.isMesh ) throw "assert";
			var j = new h3d.anim.Skin.Joint();
			getDefaultMatrixes(o.model); // store for later usage in animation
			j.index = o.model.getId();
			j.name = o.model.getName();
			o.joint = j;
			if( o.parent != null ) {
				j.parent = o.parent.joint;
				if( o.parent.isJoint ) o.parent.joint.subs.push(j);
			}
		}

		// mark skin references
		foundSkin = [];
		for( o in skins ) {
			function loopRec( o : TmpObject ) {
				for( j in o.childs ) {
					if( !j.isJoint ) continue;
					var s = getParent(j.model, "Deformer", true);
					if( s != null ) return s;
					s = loopRec(j);
					if( s != null ) return s;
				}
				return null;
			}
			var subDef = loopRec(o);
			// skip skin with no skinned bone
			if( subDef == null )
				continue;
			var def = getParent(subDef, "Deformer");
			var geoms = getParents(def, "Geometry");
			if( geoms.length == 0 ) continue;
			if( geoms.length > 1 ) throw "Single skin applied to multiple geometries not supported";
			var models = getParents(geoms[0],"Model");
			if( models.length == 0 ) continue;
			if( models.length > 1 ) throw "Single skin applied to multiple models not supported";
			var m = models[0];
			for( o2 in objects ) {
				if( o2.model == m ) {
					if (legacySkinImport) {
						foundSkin.push(o);
						o2.skin = o;
						if( o.model == null ) o.model = m;
						ignoreMissingObject(m.getId()); // make sure we don't store animation for the model (only skin object has one)
						// copy parent
						var p = o.parent;
						if( p != o2 ) {
							o2.parent.childs.remove(o2);
							o2.parent = p;
							if( p != null ) p.childs.push(o2) else root = o2;
						}
						// remove skin from hierarchy
						if( p != null ) p.childs.remove(o);
						// move not joint to new parent
						// (only first level, others will follow their respective joint)
						for( c in o.childs.copy() ) {
							if( !c.isJoint ) {
								o.childs.remove(c);
								o2.childs.push(c);
								c.parent = o2;
							}
						}
					}
					else {
						for (c in o.childs) {
							if (c.isJoint) {
								if (o2.rootJoints == null)
									o2.rootJoints = [];
								o2.rootJoints.push(c);

								if (c.model.name.toLowerCase().indexOf("root") < 0)
									continue;

								var jDef = getDefaultMatrixes(c.model);
								var modelDef = getDefaultMatrixes(m);

								var newDef = new DefaultMatrixes();
								newDef.fromMatrix(modelDef.toMatrix(false).multiplied(jDef.toMatrix(false).getInverse()));
								defaultModelMatrixes.set(m.getId(), newDef);
							}
						}
					}

					break;
				}
			}
		}

		// we need to have ignored skins objects anims first
		if( !includeGeometry )
			return;

		objects = [];
		if( root.childs.length <= 1 && root.model == null ) {
			root = root.childs[0];
			root.parent = null;
		}
		if( root != null ) indexRec(root); // reorder after we have changed hierarchy

		var hskins = new Map(), tmpGeom = new Map();
		// prepare things for skinning
		for( g in this.root.getAll("Objects.Geometry") )
			tmpGeom.set(g.getId(), { setSkin : function(_) { }, vertexCount : function() return Std.int(new hxd.fmt.fbx.Geometry(this, g).getVertices().length/3) } );

		// Sort LODs to ensure we treat them in order after
		haxe.ds.ArraySort.sort(objects, (a, b) -> compareLODNames(a.model == null ? null : a.model.getName(), b.model == null ? null : b.model.getName()));

		var hgeom = new Map();
		var hgeomCol = new Map<Int, hxd.fmt.Library.GeometryCollideData>();
		var hmat = new Map<Int,Int>();
		var hlods = new Map<String, Array<Index<Model>>>();
		var lods0Mids : Map<String, Array<Int>> = new Map();
		var index = 0;
		for( o in objects ) {

			o.index = index++;

			var model = new Model();
			model.name = o.model == null ? null : o.model.getName();
			model.parent = o.parent == null || o.parent.isJoint ? -1 : o.parent.index;
			model.follow = o.parent != null && o.parent.isJoint ? o.parent.model.getName() : null;
			var m : DefaultMatrixes;
			if (legacySkinImport) {
				var ref = o.skin == null ? o : o.skin;
				m = ref.model == null ? new DefaultMatrixes() : getDefaultMatrixes(ref.model);
			}
			else {
				m = o.model == null ? new DefaultMatrixes() : getDefaultMatrixes(o.model);
			}
			var p = new Position();
			p.x = m.trans == null ? 0 : -m.trans.x;
			p.y = m.trans == null ? 0 : m.trans.y;
			p.z = m.trans == null ? 0 : m.trans.z;
			p.sx = m.scale == null ? 1 : m.scale.x;
			p.sy = m.scale == null ? 1 : m.scale.y;
			p.sz = m.scale == null ? 1 : m.scale.z;

			if( o.model != null && o.model.getType() == "Camera" ) {
				var props = getChild(o.model, "NodeAttribute");
				var fov = 45., ratio = 16 / 9;
				for( p in props.getAll("Properties70.P") ) {
					switch( p.props[0].toString() ) {
					case "FilmAspectRatio":
						ratio = p.props[4].toFloat();
					case "FieldOfView":
						fov = p.props[4].toFloat();
					default:
					}
				}
				var fovY = 2 * Math.atan( Math.tan(fov * 0.5 * Math.PI / 180) / ratio ) * 180 / Math.PI;
				if( model.props == null ) model.props = [];
				model.props.push(CameraFOVY(fovY));
			}

			var q = m.toQuaternion(true);
			q.normalize();
			if( q.w < 0 ) q.negate();
			p.qx = q.x;
			p.qy = q.y;
			p.qz = q.z;
			model.position = p;
			model.geometry = -1;
			d.models.push(model);

			if( !o.isMesh ) continue;

			var mids : Array<Int> = [];
			var hasNormalMap = false;
			for( m in getChilds(o.model, "Material") ) {
				var mid = hmat.get(m.getId());
				if( mid != null ) {
					mids.push(mid);
					var m = d.materials[mid];
					hasNormalMap = m.normalMap != null;
					continue;
				}
				var mat = new Material();
				mid = d.materials.length;
				mids.push(mid);
				hmat.set(m.getId(), mid);
				d.materials.push(mat);

				mat.name = m.getName();
				mat.blendMode = null;

				// if there's a slight amount of opacity on the material
				// it's usually meant to perform additive blending on 3DSMax
				for( p in m.getAll("Properties70.P") ) {
					var pval = p.props[4];
					switch( p.props[0].toString() ) {
					case "Opacity":
						var v = pval.toFloat();
						if( v < 1 && v > 0.98 && mat.blendMode == null ) mat.blendMode = Add;
					default:
					}
				}

				// get texture
				var texture = getSpecChild(m, "DiffuseColor");
				if( texture != null ) {
					var path = makeTexturePath(texture);
					if( path != null ) mat.diffuseTexture = path;
				}

				// get other textures
				mat.normalMap = makeTexturePath(getSpecChild(m, "NormalMap"));
				if( mat.normalMap != null )
					hasNormalMap = true;
				var spec = getSpecChild(m, "SpecularFactor"); // 3dsMax
				if( spec == null ) spec = getSpecChild(m, "SpecularColor"); // maya
				mat.specularTexture = makeTexturePath(spec);
				if( mat.normalMap != null || mat.specularTexture != null ) {
					if( mat.props == null ) mat.props = [];
					mat.props.push(HasExtraTextures);
				}

				// get alpha map
				var transp = getSpecChild(m, "TransparentColor");
				if( transp != null ) {
					var path = transp.get("FileName").props[0].toString();
					if( path != "" ) {
						path = path.toLowerCase();
						var ext = path.split(".").pop();
						if( texture != null && path == texture.get("FileName").props[0].toString().toLowerCase() ) {
							// if that's the same file, we're doing alpha blending
							if( mat.blendMode == null && ext != "jpg" && ext != "jpeg" ) mat.blendMode = Alpha;
						} else
							throw "Alpha texture that is different from diffuse is not supported in HMD";
					}
				}

				if( mat.blendMode == null ) mat.blendMode = None;
			}

			var g = getChild(o.model, "Geometry");

			var skin = null;
			if (legacySkinImport) {
				if( o.skin != null ) {
					var rootJoints = [];
					for( c in o.skin.childs )
						if( c.isJoint )
							rootJoints.push(c.joint);
					skin = createSkin(hskins, tmpGeom, rootJoints);
					if( skin.boundJoints.length > maxBonesPerSkin ) {
						var g = new hxd.fmt.fbx.Geometry(this, g);
						var idx = g.getIndexes();
						skin.split(maxBonesPerSkin, [for( i in idx.idx ) idx.vidx[i]], mids.length > 1 ? g.getMaterialByTriangle() : null);
					}
					model.skin = makeSkin(skin);
				}
			}
			else {
				if( o.rootJoints != null ) {
					skin = createSkin(hskins, tmpGeom, [for (j in o.rootJoints) j.joint]);
					if( skin.boundJoints.length > maxBonesPerSkin ) {
						var g = new hxd.fmt.fbx.Geometry(this, g);
						var idx = g.getIndexes();
						skin.split(maxBonesPerSkin, [for( i in idx.idx ) idx.vidx[i]], mids.length > 1 ? g.getMaterialByTriangle() : null);
					}
					model.skin = makeSkin(skin);
				}
			}

			// For each LOD > 0, reorder its materials in the same order that the LOD 0
			var lodsInfos = getLODInfos(model.name);
			if (lodsInfos.lodLevel == 0)
				lods0Mids.set(lodsInfos.modelName, mids);
			if (lodsInfos.lodLevel != -1) {
				midsSortRemap = new Map<Int, Int>();
				for (idx in 0...mids.length) {
					var lod0Mids = lods0Mids.get(lodsInfos.modelName);
					for (idx2 in 0...lod0Mids.length) {
						if (mids[idx] == lod0Mids[idx2]) {
							mids[idx] = lod0Mids[idx2];
							midsSortRemap.set(idx, idx2);
							break;
						}
					}
				}
			}

			var gdata = hgeom.get(g.getId());
			if( gdata == null ) {
				var geomData = new hxd.fmt.fbx.Geometry(this, g);

				var geom = buildGeom(geomData, skin, dataOut, hasNormalMap || generateTangents);

				gdata = { gid : d.geometries.length, materials : geom.materials };
				var gdataCol = { gid : d.geometries.length, mids : mids, vbuf : geom.vbuf, ibufs : geom.ibufs };
				d.geometries.push(geom.g);
				hgeom.set(g.getId(), gdata);
				hgeomCol.set(gdataCol.gid, gdataCol);
				for ( s in d.shapes ) {
					if (s.geom == -1)
						s.geom = gdata.gid;
				}
			}
			model.geometry = gdata.gid;

			if( mids.length == 0 )
				mids = [addDefaultMaterial()];
			if( gdata.materials == null )
				model.materials = mids;
			else if (lodsInfos.lodLevel > 0) {
				var lod0Mids = lods0Mids.get(lodsInfos.modelName);
				model.materials = [for( id in gdata.materials ) lod0Mids[id]];
			}
			else
				model.materials = [for( id in gdata.materials ) mids[id]];

			if( !registerLOD(model, hlods) && lodsDecimation != null && model.skin == null && !model.isCollider() )
				addDecimatedLODs(model, mids, hgeomCol, (factor) -> buildGeom(new hxd.fmt.fbx.Geometry(this, g), skin, dataOut, hasNormalMap || generateTangents, factor));
		}

		checkLodsVertexFormat();
		removeUselessRoot();
		buildColliders(hgeomCol);
	}

	function makeTexturePath( tex : FbxNode ) {
		if( tex == null )
			return null;
		return resolveTexturePath(tex.get("FileName").props[0].toString());
	}

	public function toHMD( filePath : String, includeGeometry : Bool ) : Data {

		// if we have only animation data, make sure to export all joints positions
		// because they might be applied to a different model at runtime
		if( !includeGeometry )
			optimizeSkin = false;

		leftHandConvert();
		autoMerge();

		initData(filePath);

		addModels(includeGeometry);

		var names = getAnimationNames();
		for ( animName in names ) {
			var anim = loadAnimation(animName);
			if(anim != null)
				d.animations.push(makeAnimation(anim));
		}

		return flushData();
	}

}
