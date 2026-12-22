package hxsl;
using hxsl.Ast;
import hxsl.Debug.trace in debug;

private class Exit {
	public function new() {
	}
}

private class VarRel {
	public var v : VarDeps;
	public var fields : Int = 0;
	public function new(v) {
		this.v = v;
	}
}

private class VarDeps {
	public var v : TVar;
	public var keep : Int = 0;
	public var used : Int = 0;
	public var deps : Map<Int,VarRel>;
	public var adeps : Array<VarRel>;
	public function new(v) {
		this.v = v;
	}
}

private class WriteTo {
	public var vars : Array<VarDeps>;
	public var bits : Array<Int>;
	public function new() {
		vars = [];
		bits = [];
	}
	public function push(v,b) {
		vars.push(v);
		bits.push(b);
	}
	public function pop() {
		vars.pop();
		// pop() would box the returned Int
		bits.resize(bits.length - 1);
	}
	public function append( v: VarDeps, b : Int ) {
		for( i => v2 in vars )
			if( v2 == v ) {
				bits[i] |= b;
				return;
			}
		push(v,b);
	}
	public function appendTo( w : WriteTo ) {
		for( i => v in vars )
			w.append(v, bits[i]);
	}
}

class Dce {

	var used : Map<Int,VarDeps>;
	var channelVars : Array<TVar>;
	var markAsKeep : Bool;
	var checkBranchesFun : TExpr -> Void;
	var checkCurFun : TExpr -> Void;
	var mapExprVarFun : TExpr -> TExpr;
	var curWriteTo : WriteTo;
	var curIsAffected : WriteTo;
	var noExpr : TExpr = { e : TBlock([]), t : TVoid, p : null }; // shared to prevent allocations

	public function new() {
		checkBranchesFun = this.checkBranches; // prevent recreation of instance closure
		checkCurFun = this.checkCur;
		mapExprVarFun = e -> mapExpr(e, true);
	}

	function checkCur( e : TExpr ) {
		check(e, curWriteTo, curIsAffected);
	}

	public function dce( shaders : Array<ShaderData> ) {
		// collect vars dependencies
		used = new Map();
		channelVars = [];

		var inputs = [];
		for( s in shaders ) {
			for( v in s.vars ) {
				var i = get(v);
				if( v.kind == Input )
					inputs.push(i);
				if( v.kind == Output || v.type.match(TBuffer(_,_,RW) | TRWTexture(_)) )
					i.keep = 15;
			}
		}

		// collect dependencies
		for( s in shaders ) {
			for( f in s.funs )
				check(f.expr, new WriteTo(), new WriteTo());
		}

		var outExprs = [];
		while( true ) {

			debug("DCE LOOP");

			for( v in used )
				if( v.keep != 0 )
					markRec(v, v.keep);

			outExprs = [];
			for( s in shaders ) {
				for( f in s.funs )
					outExprs.push(mapExpr(f.expr, false));
			}

			// post add conditional branches
			markAsKeep = false;
			for( e in outExprs )
				checkBranches(e);
			if( !markAsKeep ) break;
		}

		for( s in shaders ) {
			for( f in s.funs )
				f.expr = outExprs.shift();
		}

		if( inputs.length > 0 ) {
			var anyUsed = false;
			for( v in inputs )
				if( v.used != 0 ) {
					anyUsed = true;
					break;
				}
			if( !anyUsed )
				markRec(inputs[0], 15);
		}

		for( v in used ) {
			if( v.used != 0 ) continue;
			for( s in shaders )
				s.vars.remove(v.v);
		}

		return shaders.copy();
	}

	function get( v : TVar ) {
		var vd = used.get(v.id);
		if( vd == null ) {
			vd = new VarDeps(v);
			used.set(v.id, vd);
		}
		return vd;
	}

	function varName( v : TVar, bits = 15 ) {
		return Debug.varName(v, bits);
	}

	function markRec( v : VarDeps, bits : Int ) {
		if( v.used & bits == bits ) return;
		bits &= ~v.used;
		debug(varName(v.v,bits)+" is used");
		v.used |= bits;
		if( v.adeps == null ) return;
		for( d in v.adeps ) {
			var mask = makeFieldsBits(15, bits);
			if( d.fields & mask != 0 )
				markRec(d.v, extractFieldsBits(d.fields,bits));
		}
	}

	function extractFieldsBits( fields : Int, write : Int ) {
		return ((write & 1 == 0 ? 0 : fields) | (write & 2 == 0 ? 0 : fields>>4) | (write & 4 == 0 ? 0 : fields>>8) | (write & 8 == 0 ? 0 : fields>>12)) & 15;
	}

	function makeFieldsBits( read : Int, write : Int ) {
		return read * ((write & 1) + ((write & 2) << 3) + ((write & 4) << 6) + ((write & 8) << 9));
	}

	function link( v : TVar, writeTo : WriteTo, bits = 15 ) {
		var vd = get(v);
		for( i => w in writeTo.vars ) {
			if( w == null ) {
				// mark for conditional
				if( vd.keep == 0 ) {
					debug("Force keep "+varName(vd.v));
					vd.keep = 15;
					markAsKeep = true;
				}
				continue;
			}
			if( w.deps == null ) {
				w.deps = new Map();
				w.adeps = [];
			}
			var d = w.deps.get(v.id);
			if( d == null ) {
				d = new VarRel(vd);
				w.deps.set(v.id, d);
				w.adeps.push(d);
			}
			var fields = makeFieldsBits(bits, writeTo.bits[i]);
			if( d.fields & fields != fields ) {
				d.fields |= fields;
				debug(varName(w.v,writeTo.bits[i])+" depends on "+varName(vd.v,bits));
			}
		}
	}

	function swizBits( sw : Array<Component> ) {
		var b = 0;
		for( c in sw )
			b |= 1 << c.getIndex();
		return b;
	}

	function keepVars( e : TExpr ) {
		switch( e.e ) {
		case TVar(v): get(v).keep = 15;
		default: e.iter(keepVars);
		}
	}

	function writeTarget( e : TExpr ) : TVar {
		return switch( e.e ) {
		case TVar(v): v;
		case TArray(e, _), TField(e, _), TSwiz(e, _): writeTarget(e);
		default: null;
		}
	}

	function checkWriteIndexes( e : TExpr, writeTo : WriteTo, isAffected : WriteTo ) {
		switch( e.e ) {
		case TArray(e, index):
			checkWriteIndexes(e, writeTo, isAffected);
			check(index, writeTo, isAffected);
		case TField(e, _), TSwiz(e, _):
			checkWriteIndexes(e, writeTo, isAffected);
		default:
		}
	}

	function check( e : TExpr, writeTo : WriteTo, isAffected : WriteTo ) : Void {
		switch( e.e ) {
		case TVar(v):
			link(v, writeTo);
		case TSwiz({ e : TVar(v) }, swiz):
			link(v, writeTo, swizBits(swiz));
		case TBinop(op = OpAssign | OpAssignOp(_), target = { e : TVar(v) }, e):
			if( op != OpAssign ) check(target, writeTo, isAffected);
			var v = get(v);
			writeTo.push(v,15);
			check(e, writeTo, isAffected);
			writeTo.pop();
			isAffected.append(v,15);
		case TBinop(op = OpAssign | OpAssignOp(_), target = { e : TSwiz({ e : TVar(v) },swiz) }, e):
			if( op != OpAssign ) check(target, writeTo, isAffected);
			var v = get(v);
			var bits = swizBits(swiz);
			writeTo.push(v,bits);
			check(e, writeTo, isAffected);
			writeTo.pop();
			isAffected.append(v,bits);
		case TBinop(op = OpAssign | OpAssignOp(_), target, e) if( writeTarget(target) != null ):
			if( op != OpAssign ) check(target, writeTo, isAffected);
			var v = get(writeTarget(target));
			writeTo.push(v,15);
			checkWriteIndexes(target, writeTo, isAffected);
			check(e, writeTo, isAffected);
			writeTo.pop();
			isAffected.append(v,15);
		case TBlock(el):
			var noWrite = new WriteTo();
			for( i in 0...el.length )
				check(el[i],i < el.length - 1 ? noWrite : writeTo, isAffected);
		case TVarDecl(v, init) if( init != null ):
			writeTo.push(get(v),15);
			check(init, writeTo, isAffected);
			writeTo.pop();
		case TIf(e, eif, eelse):
			var affect = new WriteTo();
			check(eif, writeTo, affect);
			if( eelse != null ) check(eelse, writeTo, affect);
			affect.appendTo(isAffected);
			writeTo.appendTo(affect);
			check(e, affect, isAffected);
		case TFor(v, it, loop):
			var affect = new WriteTo();
			check(loop, writeTo, affect);
			affect.appendTo(isAffected);
			check(it, affect, isAffected);
		case TWhile(e, loop, _):
			var affect = new WriteTo();
			check(loop, writeTo, affect);
			affect.appendTo(isAffected);
			writeTo.appendTo(affect);
			check(e, affect, isAffected);
		case TCall({ e : TGlobal(ChannelRead) }, [{ e : TVar(c) }, uv, { e : TConst(CInt(cid)) }]):
			check(uv, writeTo, isAffected);
			if( channelVars[cid] == null ) {
				channelVars[cid] = c;
				link(c, writeTo);
			} else {
				link(channelVars[cid], writeTo);
			}
		case TCall({ e : TGlobal(ChannelReadLod) }, [{ e : TVar(c) }, uv, lod, { e : TConst(CInt(cid)) }]):
			check(uv, writeTo, isAffected);
			check(lod, writeTo, isAffected);
			if( channelVars[cid] == null ) {
				channelVars[cid] = c;
				link(c, writeTo);
			} else {
				link(channelVars[cid], writeTo);
			}
		case TCall({ e : TGlobal(ImageStore)}, [{ e : TVar(v) }, uv, val]):
			var v = get(v);
			writeTo.push(v,15);
			check(uv, writeTo, isAffected);
			check(val, writeTo, isAffected);
			writeTo.pop();
			isAffected.append(v,15);
		case TCall({ e : TGlobal(AtomicAdd|AtomicAnd|AtomicOr)}, [{ e : TVar(v) }, idx, data]):
			var v = get(v);
			writeTo.push(v, 15);
			check(idx, writeTo, isAffected);
			check(data, writeTo, isAffected);
			writeTo.pop();
			isAffected.append(v, 15);
		case TCall({ e : TGlobal(ResolveSampler|ResolveBuffer)}, [handle, { e : TVar(v)}]):
			var v = get(v);
			writeTo.push(v, 15);
			check(handle, writeTo, isAffected);
			writeTo.pop();
			isAffected.append(v, 15);
		case TSyntax(_, _, args):
			for ( arg in args ) {
				keepVars(arg.e);
				if ( arg.access != Read ) {
					var tvars : Array<VarDeps> = [];
					function findTVars( e : TExpr ) {
						switch ( e.e ) {
							case TVar(v): tvars.push(get(v));
							default: e.iter(findTVars);
						}
					}
					findTVars(arg.e);
					for ( v in tvars ) {
						writeTo.push(v, 15);
						for ( arg2 in args ) {
							if ( arg2.access != Write ) check(arg2.e, writeTo, isAffected);
						}
						writeTo.pop();
						isAffected.append(v, 15);
					}
				} else {
					check(arg.e, writeTo, isAffected);
				}
			}
		default:
			var prevWriteTo = curWriteTo, prevIsAffected = curIsAffected;
			curWriteTo = writeTo;
			curIsAffected = isAffected;
			e.iter(checkCurFun);
			curWriteTo = prevWriteTo;
			curIsAffected = prevIsAffected;
		}
	}

	function checkBranches( e : TExpr ) {
		// found a branch with side effect left, this condition vars needs to be kept
		switch( e.e ) {
		case TIf(cond, _, _):
			var writeTo = new WriteTo();
			writeTo.append(null,0);
			check(cond, writeTo, new WriteTo());
		case TWhile(cond, loop, _):
			var writeTo = new WriteTo();
			writeTo.append(null,0);
			check(cond, writeTo, new WriteTo());
		default:
		}
		e.iter(checkBranchesFun);
	}

	function mapUnused( e : TExpr, ?prev : TExpr ) : TExpr {
		if( prev == null ) prev = noExpr;
		if( !e.hasSideEffect() ) return prev;
		var e2 = mapExpr(e, false);
		if( !e2.hasSideEffect() ) return prev;
		return prev == noExpr ? e2 : { e : TBlock([prev, e2]), t : TVoid, p : e.p };
	}

	function mapWriteIndexes( e : TExpr ) : TExpr {
		return switch( e.e ) {
		case TArray(e, index): mapUnused(index, mapWriteIndexes(e));
		case TField(e, _), TSwiz(e, _): mapWriteIndexes(e);
		default: noExpr;
		}
	}

	function mapExpr( e : TExpr, isVar ) : TExpr {
		switch( e.e ) {
		case TBlock(el):
			var out : Array<TExpr> = null;
			var count = 0;
			for( i in 0...el.length ) {
				var e1 = el[i];
				var isVar = isVar && i == el.length - 1;
				var e2 = mapExpr(e1, isVar);
				if( !isVar && !e2.hasSideEffect() )
					continue;
				if( out == null ) {
					if( e2 == e1 && count == i ) {
						count++;
						continue;
					}
					out = el.slice(0, count);
				}
				out.push(e2);
			}
			if( out == null ) {
				if( count == el.length ) return e;
				if( count == 0 ) return noExpr;
				out = el.slice(0, count);
			}
			return { e : TBlock(out), p : e.p, t : e.t };
		case TBinop(OpAssignOp(_), _, _) if( isVar ):
			return e.mapOpt(mapExprVarFun);
		case TVarDecl(v,e2) | TBinop(OpAssign | OpAssignOp(_), { e : (TVar(v) | TSwiz( { e : TVar(v) }, _)) }, e2) if( get(v).used == 0 ):
			if( isVar && e2 != null ) return mapExpr(e2, true);
			return e2 == null ? noExpr : mapUnused(e2);
		case TBinop(OpAssign | OpAssignOp(_), { e : TSwiz( { e : TVar(v) }, swiz) }, e2) if( get(v).used & swizBits(swiz) == 0 ):
			if( isVar ) return mapExpr(e2, true);
			return mapUnused(e2);
		case TBinop(OpAssign | OpAssignOp(_), target, e2) if( writeTarget(target) != null && get(writeTarget(target)).used == 0 ):
			var indexes = mapWriteIndexes(target);
			if( !isVar ) return mapUnused(e2, indexes);
			var value = mapExpr(e2, true);
			return indexes == noExpr ? value : { e : TBlock([indexes, value]), t : e2.t, p : e.p };
		case TCall({ e : TGlobal(ChannelRead) }, [_, uv, { e : TConst(CInt(cid)) }]):
			var c = channelVars[cid];
			return { e : TCall({ e : TGlobal(Texture), p : e.p, t : TVoid }, [{ e : TVar(c), t : c.type, p : e.p }, mapExpr(uv,true)]), t : TVoid, p : e.p };
		case TCall({ e : TGlobal(ChannelReadLod) }, [_, uv, lod, { e : TConst(CInt(cid)) }]):
			var c = channelVars[cid];
			return { e : TCall({ e : TGlobal(TextureLod), p : e.p, t : TVoid }, [{ e : TVar(c), t : c.type, p : e.p }, mapExpr(uv,true), mapExpr(lod,true)]), t : TVoid, p : e.p };
		case TCall({ e : TGlobal(ChannelFetch) }, [_, pos, { e : TConst(CInt(cid)) }]):
			var c = channelVars[cid];
			return { e : TCall({ e : TGlobal(Texel), p : e.p, t : TVoid }, [{ e : TVar(c), t : c.type, p : e.p }, mapExpr(pos,true)]), t : TVoid, p : e.p };
		case TCall({ e : TGlobal(ChannelFetch) }, [_, pos, lod, { e : TConst(CInt(cid)) }]):
			var c = channelVars[cid];
			return { e : TCall({ e : TGlobal(Texel), p : e.p, t : TVoid }, [{ e : TVar(c), t : c.type, p : e.p }, mapExpr(pos,true), mapExpr(lod,true)]), t : TVoid, p : e.p };
		case TCall({ e : TGlobal(ChannelTextureSize) }, [_, { e : TConst(CInt(cid)) }]):
			var c = channelVars[cid];
			return { e : TCall({ e : TGlobal(TextureSize), p : e.p, t : TVoid }, [{ e : TVar(c), t : c.type, p : e.p }]), t : TVoid, p : e.p };
		case TCall({ e : TGlobal(ChannelTextureSize) }, [_, lod, { e : TConst(CInt(cid)) }]):
			var c = channelVars[cid];
			return { e : TCall({ e : TGlobal(TextureSize), p : e.p, t : TVoid }, [{ e : TVar(c), t : c.type, p : e.p }, mapExpr(lod,true)]), t : TVoid, p : e.p };
		case TCall({ e : TGlobal(ResolveSampler|ResolveBuffer)}, [handle, { e : TVar(v)}]):
			if (get(v).used == 0)
				return noExpr;
			return e.mapOpt(mapExprVarFun);
		case TParenthesis(e1) | TSwiz(e1, _) | TField(e1, _) | TUnop(_, e1) if( !isVar ):
			return mapExpr(e1, false);
		case TArray(e1, e2) if( !isVar ):
			return mapUnused(e2, mapUnused(e1));
		case TBinop(op, e1, e2) if( !isVar && !op.match(OpAssign | OpAssignOp(_) | OpBoolAnd | OpBoolOr) ):
			return mapUnused(e2, mapUnused(e1));
		case TArrayDecl(el) if( !isVar ):
			var out = noExpr;
			for( e1 in el ) out = mapUnused(e1, out);
			return out;
		case TBinop(op = OpBoolAnd | OpBoolOr, e1, e2) if( !isVar ):
			var e3 = mapExpr(e2, false);
			if( !e3.hasSideEffect() )
				return mapExpr(e1, false);
			var cond = mapExpr(e1, true);
			if( op == OpBoolOr ) cond = { e : TUnop(OpNot, { e : TParenthesis(cond), t : TBool, p : cond.p }), t : TBool, p : cond.p };
			return { e : TIf(cond, e3, null), t : TVoid, p : e.p };
		case TCall({ e : TGlobal(g) }, args) if( !isVar && !g.hasSideEffect() ):
			var out = noExpr;
			for( a in args ) out = mapUnused(a, out);
			return out;
		case TIf(e1, econd, eelse):
			var econd2 = mapExpr(econd, isVar);
			var eelse2 = eelse == null ? null : mapExpr(eelse, isVar);
			if( !isVar ) {
				if( eelse2 != null && !eelse2.hasSideEffect() )
					eelse2 = null;
				if( !econd2.hasSideEffect() ) {
					if( eelse2 == null )
						return mapUnused(e1);
					econd2 = noExpr;
				}
			}
			var e2 = mapExpr(e1, true);
			if( e2 == e1 && econd2 == econd && eelse2 == eelse )
				return e;
			return { e : TIf(e2, econd2, eelse2), p : e2.p, t : e2.t };
		case TFor(v, it, loop):
			var loop2 = mapExpr(loop, false);
			if( !loop2.hasSideEffect() )
				return mapUnused(it);
			var it2 = mapExpr(it, true);
			if( it2 == it && loop2 == loop )
				return e;
			return { e : TFor(v, it2, loop2), p : e.p, t : e.t };
		case TWhile(e1, loop, normalWhile):
			var loop2 = mapExpr(loop, false);
			if( !loop2.hasSideEffect() && mapUnused(e1) == noExpr )
				return noExpr;
			var e2 = mapExpr(e1, true);
			if( e2 == e1 && loop2 == loop )
				return e;
			return { e : TWhile(e2, loop2, normalWhile), p : e2.p, t : e2.t };
		case TMeta(m, args, em):
			var em2 = mapExpr(em, isVar);
			if( !isVar && !em2.hasSideEffect() )
				return noExpr;
			if( em2 == em )
				return e;
			return { e : TMeta(m, args, em2), t : e.t, p : e.p };
		default:
			return e.mapOpt(mapExprVarFun);
		}
	}

}