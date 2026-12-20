package h2d;

/**
	`Text` alignment rules.
**/
enum Align {
	/**
		Aligns the text to the left edge.
	**/
	Left;
	/**
		Aligns the text to the right edge.

		When `Text.maxWidth` is set and/or Text size is constrained (see `Object.constraintSize`), right edge is considered the smallest of the two.

		Otherwise edge is at the `0` coordinate of the Text instance.

		See Text sample for showcase.
	**/
	Right;
	/**
		Centers the text alignment.

		When `Text.maxWidth` is set and/or Text size is constrained (see `Object.constraintSize`), center is calculated from 0 to the smallest of the two.

		Otherwise text is centered around `0` coordinate of the Text instance.

		See Text sample for showcase.
	**/
	Center;
	/**
		With respect to Text constraints, aligns the text to the right edge of the longest line width.

		When `Text.maxWidth` is set and/or Text size is constrained (see `Object.constraintSize`),
		right edge is calculated as the smallest value of the `maxWidth`, constrained width and longest line width (after word-wrap from constraints).

		Otherwise uses longest line width as the right edge.

		See Text sample for showcase.
	**/
	MultilineRight;
	/**
		Centers the text with respect to Text constraints with the longest line width.

		When `Text.maxWidth` is set and/or Text size is constrained (see `Object.constraintSize`),
		center is calculated from the to the smallest value of the `maxWidth`, constrained width and longest line width (after word-wrap from constraints).

		Otherwise calculates center from 0 to the longest line width.

		See Text sample for showcase.
	**/
	MultilineCenter;
}

/**
	A basic text renderer with multiline support.

	See [Text](https://github.com/HeapsIO/heaps/wiki/Text) section of the manual for more details.
**/
class Text extends Drawable {
	/**
		The font used to render text.
	**/
	public var font(default, set) : Font;
	/**
		Current rendered text.
	**/
	public var text(default, set) : String;
	/**
		Text RGB color. Alpha value is ignored.
	**/
	public var textColor(default, set) : Int;
	/**
		When set, limits maximum line width and causes word-wrap.
		Affects positioning of the text depending on `textAlign` value.

		When Text is affected by size constraints (see `Object.constraintSize`), smallest of the two is used for word-wrap.
	**/
	public var maxWidth(default, set) : Null<Float>;
	/**
		Adds simple drop shadow to the Text with specified offset, color and alpha.
		Causes text to be rendered twice (first drop shadow and then the text itself).
	**/
	public var dropShadow : { dx : Float, dy : Float, color : Int, alpha : Float };

	/**
		Calculated text width. Can exceed maxWidth in certain cases.
	**/
	public var textWidth(get, never) : Float;
	/**
		Calculated text height.

		Not a completely precise text metric and increments in the `Font.lineHeight` steps.
		In `HtmlText`, can be increased by various values depending on the active line font and `HtmlText.lineHeightMode` value.
	**/
	public var textHeight(get, never) : Float;
	/**
		Text align rules dictate how the text lines are positioned.
		See `Align` for specific details on each alignment mode.
	**/
	public var textAlign(default, set) : Align;
	/**
		Extra letter spacing in pixels.
	**/
	public var letterSpacing(default, set) : Float = 0;
	/**
		Extra line spacing in pixels.
	**/
	public var lineSpacing(default,set) : Float = 0;
	/**
		Allow line break.
	**/
	public var lineBreak(default,set) : Bool = true;
	/**
		When `lineBreak` is enabled, allow breaking inside a word if it does not fit on a single line.
		Without it, a word longer than `maxWidth` overflows the text bounds.
	**/
	public var wordBreak(default,set) : Bool = false;

	var glyphs : TileGroup;
	var needsRebuild : Bool;
	var trimTrailingSpaces : Bool = true;
	var currentText : String;
	var textChanged : Bool;

	var calcDone:Bool;
	var calcXMin:Float;
	var calcYMin:Float;
	var calcWidth:Float;
	var calcHeight:Float;
	var calcSizeHeight:Float;
	var constraintWidth:Float = -1;
	var realMaxWidth:Float = -1;

	var sdfShader : h3d.shader.SignedDistanceField;
	/**
		Colour glyphs (`FontChar.isColor`: emoji from the OS emoji font), drawn after `glyphs` with
		none of the text's shaders and no tint: white, with the text's alpha. Created on first use.
	**/
	var colorGlyphs : Null<TileGroup>;
	/** Turns `colorGlyphs` into the drop shadow colour for the shadow pass (a silhouette). **/
	var colorShadow : h3d.shader.FixedColor;
	var colorSegments : Array<Int> = null;

	/**
		Creates a new Text instance.
		@param font The font used to render the Text.
		@param parent An optional parent `h2d.Object` instance to which Text adds itself if set.
	**/
	public function new( font : Font, ?parent : h2d.Object ) {
		super(parent);
		this.font = resolveFont(font);
		textAlign = Left;
		text = "";
		currentText = "";
		textColor = 0xFFFFFF;
	}

	function resolveFont(font:Font) {
		while( true ) {
			if( font == null || font.type != FontGroup ) return font;
			var sub = resolveSubFont(font, this);
			if( font == sub ) throw "Recursive font";
			font = sub;
		}
	}

	function set_font(font:Font) {
		font = resolveFont(font);
		if( this.font == font ) return font;
		this.font = font;
		if ( font != null ) {
			switch( font.type ) {
				case BitmapFont:
					if ( sdfShader != null ) {
						removeShader(sdfShader);
						sdfShader = null;
					}
				case SignedDistanceField(channel, alphaCutoff, smoothing):
					if ( sdfShader == null ) {
						sdfShader = new h3d.shader.SignedDistanceField();
						addShader(sdfShader);
					}
					// Automatically use linear sampling if not designated otherwise.
					if (smooth == null) smooth = true;
					sdfShader.alphaCutoff = alphaCutoff;
					sdfShader.smoothing = smoothing;
					sdfShader.channel = channel;
					sdfShader.autoSmoothing = smoothing == -1;
				case FontGroup:
					throw "assert";
			}
		}
		if( glyphs != null ) glyphs.remove();
		glyphs = new TileGroup(font == null ? null : font.tile, this);
		glyphs.visible = false;
		rebuild();
		return font;
	}

	function set_textAlign(a) {
		if( textAlign == a ) return a;
		textAlign = a;
		rebuild();
		return a;
	}

	function set_letterSpacing(s) {
		if( letterSpacing == s ) return s;
		letterSpacing = s;
		rebuild();
		return s;
	}

	function set_lineSpacing(s) {
		if( lineSpacing == s ) return s;
		lineSpacing = s;
		rebuild();
		return s;
	}

	function set_lineBreak(b) {
		if( lineBreak == b ) return b;
		lineBreak = b;
		rebuild();
		return b;
	}

	function set_wordBreak(b) {
		if( wordBreak == b ) return b;
		wordBreak = b;
		rebuild();
		return b;
	}

	override function constraintSize(width:Float, height:Float) {
		constraintWidth = width;
		updateConstraint();
	}

	override function onAdd() {
		super.onAdd();
		rebuild();
	}

	inline function checkText() {
		if ( textChanged && text != currentText ) {
			textChanged = false;
			currentText = text;
			calcDone = false;
			needsRebuild = true;
		}
	}

	override function sync(ctx:RenderContext) {
		super.sync(ctx);
		checkText();
		if ( needsRebuild ) initGlyphs(currentText);
	}

	override function draw(ctx:RenderContext) {
		if( glyphs == null ) {
			emitTile(ctx, h2d.Tile.fromColor(0xFF00FF, 16, 16));
			return;
		}
		checkText();
		if ( needsRebuild ) initGlyphs(currentText);

		if( dropShadow != null ) {
			var oldX = absX, oldY = absY;
			absX += dropShadow.dx * matA + dropShadow.dy * matC;
			absY += dropShadow.dx * matB + dropShadow.dy * matD;
			var oldR = color.r;
			var oldG = color.g;
			var oldB = color.b;
			var oldA = color.a;
			color.setColor(dropShadow.color);
			color.a = dropShadow.alpha * oldA;
			glyphs.drawWith(ctx, this);
			drawColorShadow(ctx, color.a);
			absX = oldX;
			absY = oldY;
			color.set(oldR, oldG, oldB, oldA);
		}
		glyphs.drawWith(ctx,this);
		drawColorLayer(ctx);
	}

	/** Adds glyph `e` at (`x`, `y`): a colour glyph to the colour layer, any other to `glyphs`. **/
	function addGlyph( x : Float, y : Float, e : h2d.Font.FontChar ) {
		if( e.isColor ) {
			if( colorGlyphs == null ) {
				colorGlyphs = new TileGroup(null, this);
				colorGlyphs.visible = false;
				colorGlyphs.smooth = true;
			}
			colorGlyphs.add(x, y, e.t);
		} else
			glyphs.add(x, y, e.t);
	}

	/** Places the colour layer where the text is drawn (the current absolute matrix) with the text's alpha and blend mode, untinted. **/
	function syncColorLayer() {
		var c = colorGlyphs;
		c.absX = absX;
		c.absY = absY;
		c.matA = matA;
		c.matB = matB;
		c.matC = matC;
		c.matD = matD;
		c.blendMode = blendMode;
		c.color.set(1, 1, 1, color.a);
	}

	function drawColorLayer( ctx : RenderContext ) {
		if( colorGlyphs == null || colorGlyphs.count() == 0 ) return;
		syncColorLayer();
		colorGlyphs.drawWith(ctx, colorGlyphs);
	}

	/** The colour layer's drop shadow: its shapes in `dropShadow.color` at `alpha`, drawn at the current (offset) position. **/
	function drawColorShadow( ctx : RenderContext, alpha : Float ) {
		if( colorGlyphs == null || colorGlyphs.count() == 0 ) return;
		if( colorShadow == null ) {
			colorShadow = new h3d.shader.FixedColor();
			colorShadow.USE_ALPHA = false;
		}
		syncColorLayer();
		colorGlyphs.color.a = alpha;
		colorShadow.color.setColor(dropShadow.color);
		colorGlyphs.addShader(colorShadow);
		colorGlyphs.drawWith(ctx, colorGlyphs);
		colorGlyphs.removeShader(colorShadow);
	}

	function set_text(t : String) {
		var t = t == null ? "null" : t;
		if( t == this.text ) return t;
		this.text = t;
		textChanged = true;
		validateText();
		onContentChanged();
		return t;
	}

	/**
		Extra validation of the `text` variable when it's changed. Override to add custom validation.

		Only validation of the text is allowed, and attempting to change the text value will lead to undefined behavior.
	**/
	@:dox(show)
	function validateText() {
	}

	function rebuild() {
		calcDone = false;
		needsRebuild = true;
		onContentChanged();
	}

	/**
		Calculates and returns width of the provided `text` with settings this Text instance.
	**/
	public function calcTextWidth( text : String ) {
		if( calcDone ) {
			var ow = calcWidth, oh = calcHeight, osh = calcSizeHeight, ox = calcXMin, oy = calcYMin;
			initGlyphs(text, false);
			var w = calcWidth;
			calcWidth = ow;
			calcHeight = oh;
			calcSizeHeight = osh;
			calcXMin = ox;
			calcYMin = oy;
			return w;
		} else {
			initGlyphs(text, false);
			calcDone = false;
			return calcWidth;
		}
	}

	/**
		Perform a word-wrap of the `text` based on this Text settings.
	**/
	public function splitText( text : String ) {
		return splitRawText(text,0,0);
	}

	/**
		<span class="label">Advanced usage</span>
		Perform a word-wrap of the text based on this Text settings.
		@param text String to word-wrap.
		@param leftMargin Starting x offset of the first line.
		@param afterData Minimum remaining space required at the end of the line.
		@param font Optional overriding font to use instead of currently set.
		@param sizes Optional line width array. Will be populated with sizes of split lines if present. Sizes will include both `leftMargin` in it's first line entry.
		@param prevChar Optional character code for concatenation purposes (proper kernings).
	**/
	@:dox(show)
	function splitRawText( text : String, leftMargin = 0., afterData = 0., ?font : Font, ?sizes:Array<Float>, ?prevChar:Int = -1 ) {
		var prevChar = prevChar ?? -1;
		var maxWidth = realMaxWidth;
		if( maxWidth < 0 ) {
			if ( sizes == null )
				return text;
			else
				maxWidth = Math.POSITIVE_INFINITY;
		} else {
			maxWidth -= afterData;
		}
		if (maxWidth <= 2)
			return text;
		if ( font == null ) font = this.font;
		var lines = [];
		var x = leftMargin;
		var lastPos = 0;
		var lastBreak = -1;
		var lastBreakX = 0.;

		inline function flushLine(pos) {
			lines.push(text.substr(lastPos,pos-lastPos));
			lastPos = pos;
			if( sizes != null ) sizes.push(x);
			x = 0;
			prevChar = -1;
			lastBreak = -1;
			leftMargin = 0;
		}

		// walks clusters (hxd.Charset.clusterEnd): a surrogate pair or an emoji sequence is one
		// character that is never split; joiners / variation selectors take no space and never start a line
		var i = 0;
		var maxLen = text.length;
		while( i < maxLen ) {
			var cc = hxd.Charset.codeAt(text, i);
			if( cc == '\n'.code ) {
				flushLine(i);
				lastPos++;
				i++;
				continue;
			}
			if( hxd.Charset.isZeroWidth(cc) ) {
				i += hxd.Charset.charLength(text, i, cc);
				continue;
			}
			var next = hxd.Charset.clusterEnd(text, i);
			var startX = x;
			if( lastPos < i ) x += letterSpacing;
			var e = font.getCluster(text, i, next);
			var esize = e != null ? e.width + e.getKerningOffset(prevChar) : partsWidth(font, text, i, next, prevChar);
			x += esize;
			prevChar = cc;
			if( lineBreak ) {
				if( x > maxWidth && lastBreak >= lastPos && (!trimTrailingSpaces || !font.charset.isSpace(cc) || startX > maxWidth) ) {
					next = lastBreak + 1;
					x = lastBreakX;
					flushLine(next);
				} else if( font.charset.isBreakChar(cc) && (next == maxLen || !font.charset.isComplementChar(hxd.Charset.codeAt(text, next))) ) {
					if( leftMargin > 0 && x > maxWidth ) {
						lines.push("");
						if ( sizes != null ) sizes.push(leftMargin);
						x -= leftMargin;
					}
					if( x > maxWidth && (!trimTrailingSpaces || !font.charset.isSpace(cc)) ) {
						lastBreak = i - 1;
						lastBreakX = startX;
					} else {
						lastBreak = next - 1; // last unit of the break character
						lastBreakX = x;
					}
				} else if( wordBreak && x > maxWidth && lastPos < i ) {
					// the character goes to the next line and is measured again there
					x = startX;
					flushLine(i);
					next = i;
				}
			}
			i = next;
		}
		if( x > leftMargin ) flushLine(text.length);
		return lines.join("\n");
	}

	/** Advance of the cluster `[i, end)` of `text` after `prevChar`: its joined glyph's, or its parts'. **/
	function clusterWidth( text : String, i : Int, end : Int, prevChar : Int ) : Float {
		var e = font.getCluster(text, i, end);
		return e != null ? e.width + e.getKerningOffset(prevChar) : partsWidth(font, text, i, end, prevChar);
	}

	/**
		Width of the cluster `[i, end)` of `text` drawn as parts (`Font.getCluster` gave no glyph for
		it): its visible code points side by side, letter spacing between them.
	**/
	function partsWidth( font : Font, text : String, i : Int, end : Int, prevChar : Int ) : Float {
		var w = 0., first = true;
		while( i < end ) {
			var cc = hxd.Charset.codeAt(text, i);
			i += hxd.Charset.charLength(text, i, cc);
			if( hxd.Charset.isZeroWidth(cc) ) continue;
			var e = font.getChar(cc);
			if( !first ) w += letterSpacing;
			w += e.width + e.getKerningOffset(prevChar);
			prevChar = cc;
			first = false;
		}
		return w;
	}

	/**
		Returns cut `text` based on `progress` percentile.
		Can be used to gradually show appearing text. (Especially useful when using `HtmlText`)
	**/
	public function getTextProgress( text : String, progress : Float ) {
		if( progress >= text.length ) return text;
		return text.substr(0, Std.int(progress));
	}

	function initGlyphs( text : String, rebuild = true ) : Void {
		if( rebuild ) {
			glyphs.clear();
			if( colorGlyphs != null ) colorGlyphs.clear();
		}
		var x = 0., y = 0., xMax = 0., xMin = 0., yMin = 0., yMax = 0., prevChar = -1, linei = 0;
		var align = textAlign;
		var lines = new Array<Float>();
		var dl = font.lineHeight + lineSpacing;
		var t = splitRawText(text, 0, 0, lines);
		// at most a glyph for each character
		if( rebuild ) glyphs.reserve(t.length);

		for ( lw in lines ) {
			if ( lw > x ) x = lw;
		}
		calcWidth = x;

		switch( align ) {
		case Center, Right, MultilineCenter, MultilineRight:
			var max = if( align == MultilineCenter || align == MultilineRight ) hxd.Math.ceil(calcWidth) else realMaxWidth < 0 ? 0 : hxd.Math.ceil(realMaxWidth);
			var k = align == Center || align == MultilineCenter ? 0.5 : 1;
			for( i in 0...lines.length )
				lines[i] = Math.ffloor((max - lines[i]) * k);
			x = lines[0];
			xMin = x;
		case Left:
			x = 0;
		}

		var colors = colorSegments;
		var colorsPos = 0;
		if( colors != null && colors.length == 0 ) colors = null;
		if( rebuild ) glyphs.setDefaultColor(0xFFFFFF);
		var i = 0;
		while( i < t.length ) {
			var cc = hxd.Charset.codeAt(t, i);
			var zeroWidth = hxd.Charset.isZeroWidth(cc);
			var n = zeroWidth || cc == '\n'.code ? hxd.Charset.charLength(t, i, cc) : hxd.Charset.clusterEnd(t, i) - i;

			if( rebuild && colors != null && colors[colorsPos] >= i && colors[colorsPos] < i + n ) {
				var c = colors[colorsPos+1];
				glyphs.setDefaultColor(c,(c>>>24)/255);
				colorsPos += 2;
				if( colorsPos >= colors.length ) colors = null;
			}
			var start = i;
			i += n;
			// joiners and variation selectors: no glyph, no width
			if( zeroWidth ) continue;

			if( cc == '\n'.code ) {
				if( x > xMax ) xMax = x;
				switch( align ) {
				case Left:
					x = 0;
				case Right, Center, MultilineCenter, MultilineRight:
					x = lines[++linei];
					if( x < xMin ) xMin = x;
				}
				y += dl;
				prevChar = -1;
			} else {
				var e = font.getCluster(t, start, i);
				if( e != null ) {
					var offs = e.getKerningOffset(prevChar);
					if( rebuild ) addGlyph(x + offs, y, e);
					if( y == 0 && e.t.dy < yMin ) yMin = e.t.dy;
					var ty = y + e.t.dy + e.t.height;
					if( ty > yMax ) yMax = ty;
					x += e.width + offs + letterSpacing;
				} else {
					// a cluster the fallback cannot join: its visible code points side by side
					var k = start, pc = prevChar;
					while( k < i ) {
						var c = hxd.Charset.codeAt(t, k);
						k += hxd.Charset.charLength(t, k, c);
						if( hxd.Charset.isZeroWidth(c) ) continue;
						var e = font.getChar(c);
						var offs = e.getKerningOffset(pc);
						if( rebuild ) addGlyph(x + offs, y, e);
						if( y == 0 && e.t.dy < yMin ) yMin = e.t.dy;
						var ty = y + e.t.dy + e.t.height;
						if( ty > yMax ) yMax = ty;
						x += e.width + offs + letterSpacing;
						pc = c;
					}
				}
				prevChar = cc;
			}
		}
		if( x > xMax ) xMax = x;

		calcXMin = xMin;
		calcYMin = yMin;
		calcWidth = xMax - xMin;
		calcHeight = yMax - yMin;
		calcSizeHeight = y + (font.baseLine > 0 ? font.baseLine : font.lineHeight);
		calcDone = true;
		if ( rebuild ) needsRebuild = false;
	}

	inline function updateSize() {
		checkText();
		if ( !calcDone ) initGlyphs(text, needsRebuild);
	}

	function get_textHeight() {
		updateSize();
		return font.baseLine == 0 ? calcSizeHeight : calcSizeHeight - font.baseLine + font.lineHeight;
	}

	function get_textWidth() {
		updateSize();
		return calcWidth;
	}

	function set_maxWidth(w) {
		if( maxWidth == w ) return w;
		maxWidth = w;
		updateConstraint();
		return w;
	}

	function updateConstraint() {
		var old = realMaxWidth;
		if( maxWidth == null )
			realMaxWidth = constraintWidth;
		else if( constraintWidth < 0 )
			realMaxWidth = maxWidth;
		else
			realMaxWidth = hxd.Math.min(maxWidth, constraintWidth);
		if( realMaxWidth != old )
			rebuild();
	}

	function set_textColor(c) {
		if( this.textColor == c ) return c;
		this.textColor = c;
		var a = color.w;
		color.setColor(c);
		color.w = a;
		return c;
	}

	/**
		Set the text color segments. This is an Array containing a pair of (position,color).
		Each time the text display will reach the given position, the color will be set.
		The segment color is multiplied by the global textColor.
	**/
	public function setColorSegments( arr ) {
		colorSegments = arr;
		needsRebuild = true;
	}

	override function getBoundsRec( relativeTo : Object, out : h2d.col.Bounds, forSize : Bool ) {
		super.getBoundsRec(relativeTo, out, forSize);
		updateSize();
		var x, y, w : Float, h;
		if ( forSize ) {
			x = calcXMin;  // TODO: Should be 0 as well for consistency, but currently causes problems with Flows
			y = 0.;
			w = calcWidth;
			h = calcSizeHeight;
		} else {
			x = calcXMin;
			y = calcYMin;
			w = calcWidth;
			h = calcHeight;
		}
		addBounds(relativeTo, out, x, y, w, h);
	}

	public static dynamic function resolveSubFont( fnt : Font, text : Text ) : Font {
		return fnt.subFonts[0];
	}

}
