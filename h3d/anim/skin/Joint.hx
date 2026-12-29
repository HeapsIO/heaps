package h3d.anim.skin;

class Joint {

	public var index : Int;
	public var name : String;
	public var bindIndex : Int;
	public var splitIndex : Int;
	public var defMat : h3d.Matrix; // the default bone matrix
	public var transPos : h3d.Matrix; // inverse pose matrix
	public var parent : Joint;
	public var follow : Joint;
	public var subs : Array<Joint>;

	public var offsets : h3d.col.Bounds;
	public var offsetRay : Float;

	/**
		When animated, we will use the default bind pose translation instead of the animated translation,
		enabling retargeting on a skeleton with different proportions
	**/
	public var retargetAnim : Bool;

	public function new() {
		bindIndex = -1;
		splitIndex = -1;
		subs = [];
	}

	public function shouldReceiveAnimation() {
		return true;
	}

	#if !macro
	public function makeRuntimeData() {
		return new h3d.scene.Skin.JointData();
	}
	#end
}
