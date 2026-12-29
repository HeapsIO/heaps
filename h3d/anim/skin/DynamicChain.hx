package h3d.anim.skin;

typedef DynamicChainJoint = {
	var joint : Joint;
	var t : Float; // 0 = first joint below the anchor, 1 = tip
}

class DynamicChain {

	public var anchor : String;
	public var globalForce : Vector = new Vector(0.0, 0.0, 0.0);
	public var additive : Bool = false;
	public var lockAxis : Vector = new Vector(0, 0, 0);
	public var damping : Float = 1;
	public var stiffness : Float = 1;
	public var resistance : Float = 1;
	public var slackness : Float = 0;

	public function new( anchor : String ) {
		this.anchor = anchor;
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

	public function save() : Dynamic {
		var conf : Dynamic = { anchor : anchor };
		if( globalForce.lengthSq() != 0 )
			conf.globalForce = { x : globalForce.x, y : globalForce.y, z : globalForce.z };
		if( lockAxis.lengthSq() != 0 )
			conf.lockAxis = { x : lockAxis.x, y : lockAxis.y, z : lockAxis.z };
		if( additive )
			conf.additive = additive;
		if( damping != 1 )
			conf.damping = damping;
		if( stiffness != 1 )
			conf.stiffness = stiffness;
		if( resistance != 1 )
			conf.resistance = resistance;
		if( slackness != 0 )
			conf.slackness = slackness;
		return conf;
	}

	public function apply( skin : Skin ) {
		for( j in getJoints(skin) )
			skin.replaceJoint(j.joint, makeJoint());
	}

	public function makeJoint() : DynamicJoint {
		var joint = new DynamicJoint();
		joint.globalForce.load(globalForce);
		joint.lockAxis.load(lockAxis);
		joint.additive = additive;
		joint.damping = damping;
		joint.stiffness = stiffness;
		joint.resistance = resistance;
		joint.slackness = slackness;
		return joint;
	}

	public function getJoints( skin : Skin ) : Array<DynamicChainJoint> {
		var joints = [];
		var anchorJoint = Lambda.find(skin.allJoints, j -> j.name == anchor);
		if( anchorJoint != null )
			collectJoints(skin, anchorJoint, 0, joints);
		return joints;
	}

	function collectJoints( skin : Skin, parent : Joint, depth : Int, joints : Array<DynamicChainJoint> ) {
		for( sub in parent.subs ) {
			var tipDepth = depth + getDepthToTip(skin, sub);
			joints.push({ joint : sub, t : tipDepth == 0 ? 0. : depth / tipDepth });
			if( !isChainAnchor(skin, sub) )
				collectJoints(skin, sub, depth + 1, joints);
		}
	}

	function getDepthToTip( skin : Skin, joint : Joint ) : Int {
		if( isChainAnchor(skin, joint) )
			return 0;
		var depth = 0;
		for( sub in joint.subs )
			depth = hxd.Math.imax(depth, 1 + getDepthToTip(skin, sub));
		return depth;
	}

	function isChainAnchor( skin : Skin, joint : Joint ) : Bool {
		return Lambda.exists(skin.dynamicChains, c -> c.anchor == joint.name);
	}
}
