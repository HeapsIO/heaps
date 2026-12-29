package h3d.anim.skin;

typedef DynamicChainJoint = {
	var joint : Joint;
	var position : Float;
}

class DynamicChain {

	public var root : String;
	public var globalForce : Vector = new Vector(0.0, 0.0, 0.0);
	public var additive : Bool = false;
	public var lockAxis : Vector = new Vector(0, 0, 0);
	public var damping : Float = 1;
	public var stiffness : Float = 1;
	public var resistance : Float = 1;
	public var slackness : Float = 0;

	public function new( root : String ) {
		this.root = root;
	}

	public function load( conf : Dynamic ) {
		if( conf.globalForce != null )
			globalForce.set(conf.globalForce.x, conf.globalForce.y, conf.globalForce.z);
		if( conf.lockAxis != null )
			lockAxis.set(conf.lockAxis.x, conf.lockAxis.y, conf.lockAxis.z);
		additive = conf.additive ?? additive;
		damping = conf.damping ?? damping;
		stiffness = conf.stiffness ?? stiffness;
		resistance = conf.resistance ?? resistance;
		slackness = conf.slackness ?? slackness;
	}

	public function apply( skin : Skin ) {
		for( j in getJoints(skin) ) {
			var joint = new DynamicJoint();
			joint.globalForce.load(globalForce);
			joint.lockAxis.load(lockAxis);
			joint.additive = additive;
			joint.damping = damping;
			joint.stiffness = stiffness;
			joint.resistance = resistance;
			joint.slackness = slackness;
			skin.replaceJoint(j.joint, joint);
		}
	}

	public function getJoints( skin : Skin ) : Array<DynamicChainJoint> {
		var joints = [];
		var rootJoint = Lambda.find(skin.allJoints, j -> j.name == root);
		if( rootJoint != null )
			collectJoints(skin, rootJoint, 0, joints);
		return joints;
	}

	function collectJoints( skin : Skin, parent : Joint, depth : Int, joints : Array<DynamicChainJoint> ) {
		for( sub in parent.subs ) {
			var tipDepth = depth + getDepthBelow(skin, sub);
			joints.push({ joint : sub, position : tipDepth == 0 ? 0. : depth / tipDepth });
			if( !isChainRoot(skin, sub) )
				collectJoints(skin, sub, depth + 1, joints);
		}
	}

	function getDepthBelow( skin : Skin, joint : Joint ) : Int {
		if( isChainRoot(skin, joint) )
			return 0;
		var depth = 0;
		for( sub in joint.subs )
			depth = hxd.Math.imax(depth, 1 + getDepthBelow(skin, sub));
		return depth;
	}

	function isChainRoot( skin : Skin, joint : Joint ) : Bool {
		return Lambda.exists(skin.dynamicChains, c -> c.root == joint.name);
	}
}
