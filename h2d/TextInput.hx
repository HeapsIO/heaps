package h2d;
import hxd.Key in K;

private typedef TextHistoryElement = { t : String, c : Int, sel : { start : Int, length : Int } };

/**
	A skinnable text input handler.

	Supports text selection, keyboard cursor navigation, as well as basic hotkeys: `Ctrl + Z`, `Ctrl + Y` for undo and redo and `Ctrl + A` to select all text.
**/
class TextInput extends Text {

	/**
		Current position of the input cursor.
		When TextInput is not focused value is -1.
	**/
	public var cursorIndex : Int = -1;
	/**
		The Tile used to render the input cursor.
	**/
	public var cursorTile : h2d.Tile;
	/**
		The Tile used to render the background for selected text.
		When rendering, this Tile is stretched horizontally to fill entire selection area.
	**/
	public var selectionTile : h2d.Tile;
	/**
		The blinking interval of the cursor in seconds.
	**/
	public var cursorBlinkTime = 0.5;
	/**
		Maximum input width.
		Contrary to `Text.maxWidth` does not cause a word-wrap, but also masks out contents that are outside the max width.
	**/
	public var inputWidth : Null<Int>;
	/**
		Whether the text input allows multiple lines.
	**/
	public var multiline: Bool = false;
	/**
		If not null, represents current text selection range.
	**/
	public var selectionRange : { start : Int, length : Int };
	/**
		When disabled, user would not be able to edit the input text (selection is still available).
	**/
	public var canEdit = true;

	/**
		If set, TextInput will render provided color as a background to text interactive area.
	**/
	public var backgroundColor(get, set) : Null<Int>;

	/**
		If set, insert these characters when pressing Tab
	**/
	public var insertTabs : Null<String>;

	/**
		If set, the user cannot type or paste text beyond this number of characters (unicode code points).
	**/
	public var maxLength : Null<Int>;

	/**
		When disabled, showSoftwareKeyboard will not be called.
	**/
	public var useSoftwareKeyboard : Bool = true;

	/**
		The kind of text this input takes, given to `hxd.Window.startTextInput` when it gets the focus: a soft keyboard
		is set up for it. A `Password` input gets a keyboard that offers no suggestions, learns nothing and capitalizes
		nothing. A change takes effect the next time the input gets the focus.
	**/
	public var inputType : hxd.TextInputType = Text;

	public static dynamic function showSoftwareKeyboard(target:TextInput) {}
	public static dynamic function hideSoftwareKeyboard(target:TextInput) {}
	public dynamic function onSoftwareKeyboardEnd(isSubmit: Bool) {}

	/**
		The text an IME is composing (its pre-edit text), or `""` when none.
		It is shown at the caret, underlined, but is never part of `text`, never sent to `onChange` and never in the undo history.
	**/
	public var composition(default, null) : String = "";
	/**
		The IME's cursor inside `composition` (UTF-16 index).
	**/
	public var compositionCursor(default, null) : Int = 0;
	/**
		Length of the span of `composition` the IME has selected (being converted) from `compositionCursor`, in UTF-16 units; 0 if none.
	**/
	public var compositionLength(default, null) : Int = 0;

	var interactive : h2d.Interactive;
	var cursorText : String;
	var cursorX : Float;
	var cursorXIndex : Int;
	var cursorY : Float;
	var cursorBlink = 0.;
	var constraintHeight = -1.;
	var scrollX = 0.;
	var undo : Array<TextHistoryElement> = [];
	var redo : Array<TextHistoryElement> = [];
	var lastChange = 0.;
	var lastClick = 0.;
	var maxHistorySize = 100;
	var splitLines : Array<String>;
	var splitSource : String;
	var splitTextSize : Int;
	var compositionPos = 0;
	var compositionTile : h2d.Tile;
	var measuringText = false;
	var crFrame = -1;

	/**
		Create a new TextInput instance.
		@param font The font used to render the text.
		@param parent An optional parent `h2d.Object` instance to which TextInput adds itself if set.
	**/
	public function new(font, ?parent) {
		super(font, parent);
		trimTrailingSpaces = false;
		wordBreak = true;
		interactive = new h2d.Interactive(0, 0);
		interactive.cursor = TextInput;
		interactive.onPush = function(e:hxd.Event) {
			if( isComposing() ) commitComposition();
			onPush(e);
			if (!canEdit)
				return;
			if( !e.cancel && e.button == 0 ) {
				if( !interactive.hasFocus() ) {
					e.kind = EFocus;
					onFocus(e);
					e.kind = EPush;
					if( e.cancel ) return;
					interactive.focus();
				}
				cursorBlink = 0;
				var startIndex = textPos(e.relX, e.relY);
				if( cursorIndex != startIndex || selectionRange != null ) {
					cursorIndex = startIndex;
					selectionRange = null;
					onCursorChange();
				}
				var pt = new h2d.col.Point();
				var scene = getScene();
				if( scene == null ) return; // was removed
				scene.startCapture(function(e) {
					pt.x = e.relX;
					pt.y = e.relY;
					globalToLocal(pt);
					var index = textPos(pt.x, pt.y);
					if( index == startIndex )
						selectionRange = null;
					else if( index < startIndex )
						selectionRange = { start : index, length : startIndex - index };
					else
						selectionRange = { start : startIndex, length : index - startIndex };
					cursorIndex = index;
					onCursorChange();
					if( e.kind == ERelease || getScene() != scene )
						scene.stopCapture();
				});
			}
		};
		interactive.onKeyDown = function(e:hxd.Event) {
			// while the IME composes, its editing/navigation keys belong to it
			if( isComposing() && isImeKey(e) ) return;
			onKeyDown(e);
			handleKey(e);
		};
		interactive.onTextInput = function(e:hxd.Event) {
			// a commit replaces the composition
			if( isComposing() ) endComposition();
			onTextInput(e);
			handleKey(e);
		};
		interactive.onTextComposition = function(e:hxd.Event) {
			onTextComposition(e);
			handleComposition(e);
		};
		interactive.onFocus = function(e) {
			onFocus(e);
			var win = hxd.Window.getInstance();
			// the field's rect first, so the software keyboard / IME starts at this field and not the previous one
			if( canEdit && !e.cancel ) syncTextInputArea();
			if ( useSoftwareKeyboard && canEdit )
				showSoftwareKeyboard(this);
			if( canEdit && !e.cancel && win != null )
				win.startTextInput(inputType);
		}
		interactive.onFocusLost = function(e) {
			commitComposition();
			onFocusLost(e);
			if( !e.cancel ) onBlur();
		};

		interactive.onClick = function(e) {
			onClick(e);
			if( e.cancel ) return;
			var t = haxe.Timer.stamp();
			// double click to select current word
			if( t - lastClick < 0.3 && getTextLength() != 0 ) {
				var start = getWordStart();
				selectionRange = { start : getWordStart(), length : getWordEnd() - start };
				cursorIndex = selectionRange.start + selectionRange.length;
			}
			lastClick = t;
		};

		interactive.onKeyUp = function(e) onKeyUp(e);
		interactive.onRelease = function(e) onRelease(e);
		interactive.onKeyUp = function(e) onKeyUp(e);
		interactive.onMove = function(e) onMove(e);
		interactive.onOver = function(e) onOver(e);
		interactive.onOut = function(e) onOut(e);
		interactive.onWheel = function(e) e.propagate = true;

		interactive.cursor = TextInput;

		addChildAt(interactive, 0);
	}

	override function constraintSize(width:Float, height:Float) {
		super.constraintSize(width, height);
		constraintHeight = height;
	}

	function getVisibleLines() {
		var v = Math.ceil(constraintHeight / font.lineHeight);
		if( v <= 0 ) v = 10;
		return v;
	}

	function handleKey( e : hxd.Event ) {
		if( e.cancel || cursorIndex < 0 )
			return;

		var oldIndex = cursorIndex;
		var oldText = text;

		switch( e.keyCode ) {
		case K.UP if( multiline ):
			moveCursorVertically(-1);
		case K.DOWN if( multiline ):
			moveCursorVertically(1);
		case K.PGUP if( multiline ):
			moveCursorVertically(-getVisibleLines());
		case K.PGDOWN if( multiline ):
			moveCursorVertically(getVisibleLines());
		case K.LEFT if (K.isDown(K.CTRL)):
			cursorIndex = getWordStart();
			onCursorChange();
		case K.LEFT:
			if( cursorIndex > 0 ) {
				cursorIndex = prevCursor(cursorIndex);
				onCursorChange();
			}
		case K.RIGHT if (K.isDown(K.CTRL)):
			cursorIndex = getWordEnd();
			onCursorChange();
		case K.RIGHT:
			if( cursorIndex < getTextLength() ) {
				cursorIndex = nextCursor(cursorIndex);
				onCursorChange();
			}
		case K.HOME:
			if( multiline && !K.isDown(K.CTRL)) {
				var currentLine = getCurrentLine();
				cursorIndex = currentLine.startIndex;
			} else cursorIndex = 0;
			onCursorChange();
		case K.END:
			if( multiline && !K.isDown(K.CTRL)) {
				var currentLine = getCurrentLine();
				cursorIndex = currentLine.startIndex + currentLine.value.length - 1;
			} else cursorIndex = getTextLength();
			onCursorChange();
		case K.BACKSPACE, K.DELETE if( selectionRange != null ):
			if( !canEdit ) return;
			beforeChange();
			cutSelection();
			onChange();
		case K.DELETE:
			if( cursorIndex < getTextLength() && canEdit ) {
				beforeChange();
				if( selectionRange == null )
					selectionRange = { start : cursorIndex, length : K.isDown(K.CTRL) ? getWordEnd() - cursorIndex : nextCursor(cursorIndex) - cursorIndex };
				cutSelection(false);
				onChange();
			}
		case K.BACKSPACE:
			if( cursorIndex > 0 && canEdit ) {
				beforeChange();
				if( selectionRange == null ) {
					var newIndex = K.isDown(K.CTRL) ? getWordStart() : prevCursor(cursorIndex);
					selectionRange = { start : newIndex , length : cursorIndex - newIndex };
				}
				cutSelection(true);
				onChange();
			}
		case K.ESCAPE:
			cursorIndex = -1;
			interactive.blur();
			return;
		case K.ENTER, K.NUMPAD_ENTER:
			if(!multiline) {
				cursorIndex = -1;
				interactive.blur();
				if( canEdit ) onSubmit();
				return;
			} else if( canEdit ) {
				inputText("\n");
			}
		case K.Z if( K.isDown(K.CTRL) ):
			if( undo.length > 0 && canEdit ) {
				redo.push(curHistoryState());
				setState(undo.pop());
				onChange();
			}
			return;
		case K.Y if( K.isDown(K.CTRL) ):
			if( redo.length > 0 && canEdit ) {
				undo.push(curHistoryState());
				setState(redo.pop());
				onChange();
			}
			return;
		case K.A if (K.isDown(K.CTRL)):
			if (text != "") {
				cursorIndex = getTextLength();
				selectionRange = {start: 0, length: cursorIndex};
				onCursorChange();
			}
			return;
		case K.C if (K.isDown(K.CTRL)):
			if( text != "" && selectionRange != null ) {
				hxd.System.setClipboardText(getSelectedText());
			}
		case K.X if (K.isDown(K.CTRL)):
			if( text != "" && selectionRange != null ) {
				if(hxd.System.setClipboardText(getSelectedText())) {
					if( !canEdit ) return;
					beforeChange();
					cutSelection();
					onChange();
				}
			}
		case K.V if (K.isDown(K.CTRL)):
			if( !canEdit ) return;
			var t = hxd.System.getClipboardText();
			if( t != null && t.length > 0 )
				inputText(t.split("\r\n").join("\n").split("\r").join("\n"));
		case K.TAB if( insertTabs != null && canEdit ):
			inputText(insertTabs);
		default:
			if( e.kind == EKeyDown )
				return;
			if( e.charCode != 0 && canEdit ) {
				var t = typedChar(e.charCode);
				if( t == null ) return;
				inputText(t);
			}
		}

		cursorBlink = 0.;

		if( K.isDown(K.SHIFT) && text == oldText ) {

			if( cursorIndex == oldIndex ) return;

			if( selectionRange == null )
				selectionRange = oldIndex < cursorIndex ? { start : oldIndex, length : cursorIndex - oldIndex } : { start : cursorIndex, length : oldIndex - cursorIndex };
			else if( oldIndex == selectionRange.start ) {
				selectionRange.length += oldIndex - cursorIndex;
				selectionRange.start = cursorIndex;
			} else
				selectionRange.length += cursorIndex - oldIndex;

			if( selectionRange.length == 0 )
				selectionRange = null;
			else if( selectionRange.length < 0 ) {
				selectionRange.start += selectionRange.length;
				selectionRange.length = -selectionRange.length;
			}
			onCursorChange();

		} else if( oldText != text || cursorIndex != oldIndex )
			selectionRange = null;

	}

	/**
		When lineBreak is enabled and some word wrapping operation applies, the cursorIndex no
		longer represent the position in the exact text but in the wrapped text, including
		inserted newlines. This function allows to translate the cursor position into the position
		into the text. Use getCursorPos to convert the text position into a cursor position.
		While composing, both work on `displayText()`.
	**/
	public function getTextPos( cursor : Int ) {
		var text = displayText();
		var lines = text.split("\n"); // real newlines
		var pos = 0;
		for( line in lines ) {
			for( p in splitRawText(line).split("\n") ) {
				if( cursor <= p.length )
					return pos + cursor;
				pos += p.length;
				cursor -= p.length + 1;
			}
			pos++;
		}
		return hxd.Math.iclamp(pos, 0, text.length);
	}

	/**
		See getTextPos()
	**/
	public function getCursorPos( pos : Int ) {
		var lines = displayText().split("\n"); // real newlines
		var cursor = 0;
		var spos = 0;
		for( line in lines ) {
			for( p in splitRawText(line).split("\n") ) {
				if( (pos - spos) <= p.length )
					return (pos - spos) + cursor;
				spos += p.length;
				cursor += p.length + 1;
			}
			spos++;
		}
		return cursor;
	}

	/**
		Convert a text line number into a display line number.
		First line is 0. See getTextPos() and getCursorPos().
	**/
	public function getCursorLine( line : Int ) {
		var lines = displayText().split("\n"); // real newlines
		var cursor = 0;
		for( l in lines ) {
			if( line == 0 ) return cursor;
			cursor += splitRawText(l).split("\n").length;
			line--;
		}
		return cursor;
	}

	function inputText( t : String ) {
		if( maxLength != null ) {
			var room = maxLength - (text : UnicodeString).length;
			if( selectionRange != null ) {
				var start = getTextPos(selectionRange.start);
				room += (text.substr(start, getTextPos(selectionRange.start + selectionRange.length) - start) : UnicodeString).length;
			}
			if( (t : UnicodeString).length > room ) {
				if( room <= 0 && selectionRange == null ) return;
				t = room <= 0 ? "" : (t : UnicodeString).substr(0, room);
			}
		}
		beforeChange();
		if( selectionRange != null )
			cutSelection();
		var pos = snapPos(getTextPos(cursorIndex));
		text = text.substr(0, pos) + t + text.substr(pos);
		pos += t.length;
		cursorIndex = getCursorPos(pos);
		onChange();
	}

	function cutSelection( ?back ) {
		if(selectionRange == null) return false;
		var pos = getTextPos(selectionRange.start);
		var end = getTextPos(selectionRange.start + selectionRange.length);
		if( pos == end && back != null ) {
			if( back ) pos-- else end++;
		}
		// never cut half of a surrogate pair
		pos = snapPosBack(pos);
		end = snapPos(end);
		text = text.substr(0, pos) + text.substr(end);
		cursorIndex = getCursorPos(pos);
		selectionRange = null;
		return true;
	}

	/**
		This function is used to code the behavior of Ctrl-Left/Right word skipping.
		By default it uses charset.isSpace but can be customized.
	**/
	public dynamic function isWordLimit( pos : Int ) {
		return font.charset.isSpace(StringTools.fastCodeAt(text, pos));
	}

	function getWordEnd() {
		var len = getTextLength();
		if (cursorIndex >= len) {
			return len;
		}
		// ret walks the text itself, so it stops at the end of the TEXT: getTextLength
		// is the expanded length, longer than the text by one per inserted line break,
		// and bounding a text position with it runs past the end.
		var max = text.length;
		var ret = getTextPos(cursorIndex);
		while (ret < max && isWordLimit(ret)) ret++;
		while (ret < max && !isWordLimit(ret)) ret++;
		return snapCursor(getCursorPos(ret));
	}

	function getWordStart() {
		if (cursorIndex <= 0) {
			return 0;
		}
		var ret = getTextPos(cursorIndex);
		while (ret > 0 && isWordLimit(ret-1)) ret--;
		while (ret > 0 && !isWordLimit(ret-1)) ret--;
		return snapCursor(getCursorPos(ret));
	}

	function moveCursorVertically(yDiff: Int){
		if( !multiline || yDiff == 0 )
			return;
		var lines = [];
		var cursorLineIndex = -1, currLineIndex = 0, currIndex = 0;
		for( line in getSplitLines() ) {
			lines.push( { line: line, startIndex: currIndex } );
			var prevIndex = currIndex;
			currIndex += line.length;
			if( cursorIndex >= prevIndex && cursorIndex < currIndex )
				cursorLineIndex = currLineIndex;
			currLineIndex++;
		}
		if( cursorLineIndex == -1 )
			return;
		var inSelect = hxd.Key.isDown(hxd.Key.SHIFT);
		var destinationIndex = hxd.Math.iclamp(cursorLineIndex + yDiff, inSelect ? -1 : 0, inSelect ? lines.length : lines.length - 1);
		if (destinationIndex == cursorLineIndex)
			return;
		// We're moving down from the last line, move to the end of the line
		if( destinationIndex == lines.length) {
			cursorIndex = getTextLength();
			onCursorChange();
			return;
		}
		// We're moving up from the first line, snap to beginning
		if( destinationIndex == -1 ) {
			cursorIndex = 0;
			onCursorChange();
			return;
		}
		var current = lines[cursorLineIndex];
		var xOffset = 0.;
		var prevCC: Null<Int> = null;
		// both lines are measured a cluster at a time, joiners and selectors taking no space
		var cI = 0;
		while( current.startIndex + cI < cursorIndex && cI < current.line.length ) {
			var cc = hxd.Charset.codeAt(current.line, cI);
			if( hxd.Charset.isZeroWidth(cc) ) {
				cI += hxd.Charset.charLength(current.line, cI, cc);
				continue;
			}
			var end = hxd.Charset.clusterEnd(current.line, cI);
			xOffset += clusterWidth(current.line, cI, end, prevCC == null ? -1 : prevCC) + letterSpacing;
			cI = end;
			prevCC = cc;
		}
		var destination = lines[destinationIndex];
		var currOffset = 0.;
		prevCC = null;
		var cI = 0;
		while( cI < destination.line.length ) {
			var cc = hxd.Charset.codeAt(destination.line, cI);
			var start = cI;
			if( hxd.Charset.isZeroWidth(cc) ) {
				cI += hxd.Charset.charLength(destination.line, cI, cc);
				continue;
			}
			cI = hxd.Charset.clusterEnd(destination.line, cI);
			var newCurrOffset = currOffset + clusterWidth(destination.line, start, cI, prevCC == null ? -1 : prevCC) + letterSpacing;
			if( newCurrOffset > xOffset ) {
				cursorIndex = destination.startIndex + (xOffset - currOffset < newCurrOffset - xOffset ? start : cI);
				cursorIndex = snapCursor(cursorIndex);
				onCursorChange();
				return;
			}
			currOffset = newCurrOffset;
			prevCC = cc;
		}
		cursorIndex = destination.startIndex + destination.line.length;
		// The last character in this line may be the \n, check for this and move back by one.
		// we can't just assume this because the last line typically won't end with a newline.
		if( destination.line.charAt(destination.line.length-1) == "\n")
			cursorIndex--;
		cursorIndex = snapCursor(cursorIndex);
		onCursorChange();
	}

	function setState(h:TextHistoryElement) {
		text = h.t;
		cursorIndex = h.c;
		selectionRange = h.sel;
		if( selectionRange != null )
			cursorIndex = selectionRange.start + selectionRange.length;
	}

	function curHistoryState() : TextHistoryElement {
		return { t : text, c : cursorIndex, sel : selectionRange == null ? null : { start : selectionRange.start, length : selectionRange.length } };
	}

	/**
		Load the state from a previous input, copy the current text, cursor position, selection etc.
		This allows to continue uninterrupted input experience while the input component has been reset/rebuild
	**/
	public function loadState( from : TextInput, focus=false ) {
		if( from == null )
			return;
		this.undo = from.undo;
		this.redo = from.redo;
		this.text = from.text;
		this.cursorIndex = from.cursorIndex;
		this.scrollX = from.scrollX;
		this.selectionRange = from.selectionRange;
		this.cursorBlinkTime = from.cursorBlinkTime;
		if( focus ) this.focus();
	}

	public function clearUndo() {
		undo = [];
		redo = [];
	}

	function beforeChange() {
		var t = haxe.Timer.stamp();
		if( t - lastChange < 1 ) {
			lastChange = t;
			return;
		}
		lastChange = t;
		undo.push(curHistoryState());
		redo = [];
		while( undo.length > maxHistorySize ) undo.shift();
	}

	/**
		The expanded text length, including inserted line breaks.
	**/
	public function getTextLength() {
		getSplitLines();
		return splitTextSize;
	}

	function getSplitLines() {
		// Kept for the text they were split from, not while `textChanged` is clear: Text leaves
		// that set for good when a text is set to what is already laid out (a new field's "",
		// or a text changed and changed back), and `sync` asks for the lines on every frame.
		var shown = displayText();
		if( splitLines != null && !needsRebuild && shown == splitSource )
			return splitLines;
		splitSource = shown;
		var lines = shown.split('\n');
		splitLines = [];
		splitTextSize = 0;
		for(l in lines) {
			for( l in splitText(l).split('\n') ) {
				splitLines.push(l+'\n');
				splitTextSize += l.length + 1;
			}
		}
		if( splitTextSize > 0 ) splitTextSize--;
		return splitLines;
	}

	function getCurrentLine() : {value: String, startIndex: Int} {
		var lines = getSplitLines();
		var currIndex = 0;
		for( i in 0...lines.length ) {
			var newCurrIndex = currIndex + lines[i].length;
			if( cursorIndex < newCurrIndex )
				return { value: lines[i], startIndex: currIndex };
			currIndex = newCurrIndex;
		}
		return { value: '', startIndex: -1 };
	}

	function getCursorXOffset() {
		var lines = getSplitLines();
		var offset = cursorIndex;
		var currLine = getCurrentLine().value;
		var currIndex = 0;

		for(i in 0...lines.length) {
			currIndex += lines[i].length;
			if(cursorIndex < currIndex) {
				break;
			} else {
				offset -= lines[i].length;
			}
		}

		return calcTextWidth(currLine.substr(0, offset));
	}

	function getCursorYOffset() {
		// return 0.0;
		var lines = getSplitLines();
		var currIndex = 0;
		var lineNum = 0;

		for(i in 0...lines.length) {
			currIndex += lines[i].length;
			if(cursorIndex < currIndex) {
				lineNum = i;
				break;
			}
		}

		return lineNum * font.lineHeight;
	}

	/**
		Returns a String representing currently selected text area or `null` if no text is selected.
	**/
	public function getSelectedText() : String {
		if( selectionRange == null )
			return null;
		var pos = getTextPos(selectionRange.start);
		var end = getTextPos(selectionRange.start + selectionRange.length);
		return text.substr(pos, end - pos);
	}

	override function set_text(t:String) {
		super.set_text(t);
		if( cursorIndex > getTextLength() ) cursorIndex = getTextLength();
		return t;
	}

	override function set_font(f) {
		super.set_font(f);
		cursorTile = h2d.Tile.fromColor(0xFFFFFF, 1, font.size);
		cursorTile.dy = 2;
		selectionTile = h2d.Tile.fromColor(0x3399FF, 0, hxd.Math.ceil(font.lineHeight));
		return f;
	}

	override function splitRawText(text:String, leftMargin:Float = 0., afterData:Float = 0., ?font:Font, ?sizes:Array<Float>, ?prevChar:Int = -1):String {
		if( !multiline )
			return text;
		return super.splitRawText(text, leftMargin, afterData, font, sizes, prevChar);
	}

	function getInputWidth() : Int {
		if( inputWidth != null )
			return inputWidth;
		if( realMaxWidth >= 0 )
			return Math.ceil(realMaxWidth);
		return -1;
	}

	override function initGlyphs(text:String, rebuild = true):Void {
		// the field's own text is laid out with the composition in it; text measured by calcTextWidth is not
		if( composition != "" && !measuringText && text == this.text )
			text = displayText();
		super.initGlyphs(text, rebuild);
		if( rebuild ) {
			splitLines = null;
			this.calcWidth += cursorTile.width; // cursor end pos
			var iw = getInputWidth();
			if( iw >= 0 && this.calcWidth > iw ) this.calcWidth = iw;
		}
	}

	override function calcTextWidth( text : String ) : Float {
		var old = measuringText;
		measuringText = true;
		var w = super.calcTextWidth(text);
		measuringText = old;
		return w;
	}

	function textPos( x : Float, y : Float ) {
		x += scrollX;
		var lineIndex = Math.floor(y / font.lineHeight);
		var lines = getSplitLines();
		lineIndex = hxd.Math.iclamp(lineIndex, 0, lines.length - 1);
		var selectedLine = lines[lineIndex];
		var pos = 0;
		for(i in 0...lineIndex) {
			pos += lines[i].length;
		}

		// the caret goes before the first character (with its selectors) whose right edge is past x
		var linePos = 0;
		while( linePos < selectedLine.length ) {
			var end = charEnd(selectedLine, linePos);
			if( calcTextWidth(selectedLine.substr(0, end)) > x )
				return snapCursor(pos + linePos);
			linePos = end;
		}
		return snapCursor(pos + selectedLine.length - 1);
	}

	/**
		True if the caret may not stop at the cursor index `i`: inside a character, which is a whole
		cluster (`hxd.Charset.clusterEnd`: a surrogate pair, an emoji sequence) with the joiners and
		selectors after it, whether it draws as one glyph or as parts.
	**/
	function inPair( i : Int ) : Bool {
		return isPairAt(displayText(), getTextPos(i));
	}

	/** True if the raw text position `p` in `t` is inside a character (see `inPair`). **/
	function isPairAt( t : String, p : Int ) : Bool {
		if( p <= 0 || p >= t.length ) return false;
		return charStartBefore(t, p) != p;
	}

	/**
		The start of the character (see `inPair`) holding the raw position `p` of `t`: characters are
		found by walking from the start of the line, since a flag's regional indicators pair up from
		the start of their run.
	**/
	static function charStartBefore( t : String, p : Int ) : Int {
		var q = p;
		while( q > 0 && StringTools.fastCodeAt(t, q - 1) != "\n".code ) q--;
		var start = q;
		while( q < p ) {
			start = q;
			q = charEnd(t, q);
		}
		return q == p ? p : start;
	}

	/** A raw text position inside a character (see `inPair`) moves to after it and its selectors. **/
	function snapPos( p : Int ) : Int {
		var t = displayText();
		if( p <= 0 || p >= t.length ) return p;
		var s = charStartBefore(t, p);
		return s == p ? p : charEnd(t, s);
	}

	/** A raw text position inside a character (see `inPair`) moves to before it. **/
	function snapPosBack( p : Int ) : Int {
		var t = displayText();
		if( p <= 0 || p >= t.length ) return p;
		return charStartBefore(t, p);
	}

	/** One character forward from the cursor index `i`, stepping over a surrogate pair and its selectors as one. **/
	function nextCursor( i : Int ) : Int {
		if( i >= getTextLength() ) return i;
		var j = i + 1;
		if( inPair(j) ) {
			var k = getCursorPos(snapPos(getTextPos(j)));
			if( k > i ) j = k;
		}
		return j;
	}

	/** One character back from the cursor index `i`, stepping over a surrogate pair and its selectors as one. **/
	function prevCursor( i : Int ) : Int {
		if( i <= 0 ) return 0;
		var j = i - 1;
		if( inPair(j) ) {
			var k = getCursorPos(snapPosBack(getTextPos(j)));
			if( k < i ) j = k;
		}
		return j;
	}

	/** Moves a cursor index that falls inside a character (see `inPair`) to after it. **/
	function snapCursor( i : Int ) : Int {
		return i > 0 && inPair(i) ? getCursorPos(snapPos(getTextPos(i))) : i;
	}

	/** The raw position in `s` after the character (cluster) at `p` and any joiners / selectors following it. **/
	static function charEnd( s : String, p : Int ) : Int {
		p = hxd.Charset.clusterEnd(s, p);
		while( p < s.length ) {
			var c = hxd.Charset.codeAt(s, p);
			if( !hxd.Charset.isZeroWidth(c) ) break;
			p += hxd.Charset.charLength(s, p, c);
		}
		return p;
	}

	function syncInteract() {
		var lines = getSplitLines();
		var iw = getInputWidth();
		interactive.width = iw >= 0 ? iw : textWidth;
		var ih = font.lineHeight * (lines.length == 0 ? 1 : lines.length);
		if( multiline && constraintHeight >= 0 && ih < constraintHeight ) ih = constraintHeight;
		interactive.height = ih;
	}

	override function onRemove() {
		// leaving the scene drops the focus without a focus-lost event (hxd.SceneEvents.onRemove):
		// blur first so a composition is committed and text input is stopped
		if( interactive.hasFocus() ) {
			interactive.blur();
			if( interactive.hasFocus() ) {
				// onFocusLost cancelled the blur, but the field is going anyway
				commitComposition();
				onBlur();
			}
		}
		super.onRemove();
	}

	override function getBoundsRec(relativeTo:Object, out:h2d.col.Bounds, forSize:Bool) {
		syncInteract();
		super.getBoundsRec(relativeTo, out, forSize);
	}

	override function sync(ctx) {
		syncInteract();
		super.sync(ctx);
		if( cursorIndex >= 0 && interactive.hasFocus() )
			syncTextInputArea();
	}

	override function draw(ctx:RenderContext) {
		var iw = getInputWidth();
		if( multiline ) {
			iw = -1;
			scrollX = 0;
		}
		if( iw >= 0 ) {
			var h = localToGlobal(new h2d.col.Point(iw, font.lineHeight * (getSplitLines().length)));
			ctx.clipRenderZone(absX, absY, h.x - absX, h.y - absY);
		}

		var lastCursorY = cursorY;
		var shownText = displayText();
		if( cursorIndex >= 0 && (shownText != cursorText || cursorIndex != cursorXIndex) ) {
			if( cursorIndex > getTextLength() ) cursorIndex = getTextLength();
			cursorText = shownText;
			cursorXIndex = cursorIndex;
			cursorX = getCursorXOffset();
			cursorY = getCursorYOffset();
			if( iw >= 0 && cursorX - scrollX >= iw )
				scrollX = cursorX - iw + 1;
			else if( cursorX < scrollX && cursorIndex > 0 )
				scrollX = cursorX - hxd.Math.imin(iw, Std.int(cursorX));
			else if( cursorX < scrollX )
				scrollX = cursorX;
		}

		if( multiline && cursorY != lastCursorY ) {
			// ensure cursor in scroll
			var p = parentContainer;
			var pt = localToGlobal(new h2d.col.Point(cursorX, cursorY));
			while( p != null ) {
				if( p.scrollToPos(pt) )
					break;
				p = p.parentContainer;
			}
			var pt = localToGlobal(new h2d.col.Point(cursorX, cursorY + font.lineHeight));
			while( p != null ) {
				if( p.scrollToPos(pt) )
					break;
				p = p.parentContainer;
			}
		}

		absX -= scrollX * matA;
		absY -= scrollX * matC;

		if( selectionRange != null ) {
			var lines = getSplitLines();
			var lineOffset = 0;

			for(i in 0...lines.length) {
				var line = lines[i];

				var selEnd = line.length;

				if(selectionRange.start >= lineOffset + line.length || selectionRange.start + selectionRange.length < lineOffset) {
					lineOffset += line.length;
					continue;
				}

				var selStart = Math.floor(Math.max(0, selectionRange.start - lineOffset));
				var selEnd = Math.floor(Math.min(line.length - selStart, selectionRange.length + selectionRange.start - lineOffset - selStart));

				var selectionPos = calcTextWidth(line.substr(0, selStart));
				var selectionSize = calcTextWidth(line.substr(selStart, selEnd));
				if( selectionRange.start + selectionRange.length == cursorIndex || selectionSize == 0 ) selectionSize += cursorTile.width; // last pixel

				selectionTile.dx += selectionPos;
				selectionTile.dy += i * font.lineHeight;
				selectionTile.width += selectionSize;
				emitTile(ctx, selectionTile);
				selectionTile.dx -= selectionPos;
				selectionTile.dy -= i * font.lineHeight;
				selectionTile.width -= selectionSize;
				lineOffset += line.length;
			}
		}

		super.draw(ctx);
		if( composition != "" )
			drawComposition(ctx);
		absX += scrollX * matA;
		absY += scrollX * matC;

		if( cursorIndex >= 0 ) {
			cursorBlink += ctx.elapsedTime;
			if( cursorBlink % (cursorBlinkTime * 2) < cursorBlinkTime ) {
				cursorTile.dx += cursorX - scrollX;
				cursorTile.dy += cursorY;
				emitTile(ctx, cursorTile);
				cursorTile.dx -= cursorX - scrollX;
				cursorTile.dy -= cursorY;
			}
		}

		if( iw >= 0 )
			ctx.popRenderZone();
	}

	/**
		Sets focus on this `TextInput`.
	**/
	public function focus( autoSelect=false ) {
		interactive.focus();
		if( cursorIndex < 0 ) {
			cursorIndex = 0;
			if( autoSelect && text != "" && !multiline ) selectionRange = { start : 0, length : getTextLength() };
		}
	}

	function onBlur() {
		// TextInput.blur() also lands here for a field that is not focused: leave another field's text input alone
		var hadFocus = interactive.hasFocus();
		cursorIndex = -1;
		selectionRange = null;
		hideSoftwareKeyboard(this);
		// always stopped, even when focus moves straight to another field: this is what makes the IME drop its copy of the composition
		var win = hxd.Window.getInstance();
		if( hadFocus && win != null )
			win.stopTextInput();
	}

	function onCursorChange() {
	}

	public function blur() {
		onBlur();
		interactive.blur();
	}

	/**
		Checks if TextInput is currently focused.
	**/
	public function hasFocus() {
		return interactive.hasFocus();
	}

	// ---- IME composition ----

	/**
		Checks if an IME composition is showing in the field. See `composition`.
	**/
	public function isComposing() : Bool {
		return composition != "";
	}

	/**
		Returns the text as displayed: `text` with the current `composition` inserted where it started.
		Same as `text` when not composing.
	**/
	public function displayText() : String {
		if( composition == "" ) return text;
		var pos = compositionStart();
		return text.substr(0, pos) + composition + text.substr(pos);
	}

	/**
		Inserts the current composition into `text` as if typed (one undo step, `onChange` once) and ends it.
		Does nothing when not composing. Called when the field loses focus or is clicked while composing.
		If text input is on, it is restarted so that the IME drops its own copy of the composition and cannot commit it a second time.
	**/
	public function commitComposition() : Void {
		if( composition == "" ) return;
		var t = typedText(composition);
		var pos = compositionStart();
		endComposition();
		var win = hxd.Window.getInstance();
		if( win != null && win.textInputActive && interactive.hasFocus() ) {
			win.stopTextInput();
			win.startTextInput(inputType);
		}
		if( t == "" || !canEdit ) return;
		beforeChange();
		text = text.substr(0, pos) + t + text.substr(pos);
		if( cursorIndex >= 0 ) {
			cursorIndex = getCursorPos(pos + t.length);
			selectionRange = null;
		}
		onChange();
	}

	/** Where the composition sits in `text` (the caret's text position when it started). **/
	inline function compositionStart() {
		return hxd.Math.iclamp(compositionPos, 0, text.length);
	}

	function handleComposition( e : hxd.Event ) {
		if( e.cancel || !canEdit || cursorIndex < 0 || !interactive.hasFocus() )
			return;
		var s = e.composition == null ? "" : e.composition;
		if( s == "" ) {
			// ended or cancelled; an empty one with nothing composing (sent at start and after a commit) changes nothing
			if( composition != "" ) {
				endComposition();
				cursorBlink = 0;
			}
			return;
		}
		if( composition == "" ) {
			// starting: it replaces the selection, as typing a character would
			if( selectionRange != null ) {
				beforeChange();
				cutSelection();
				onChange();
			}
			compositionPos = getTextPos(cursorIndex);
		}
		composition = s;
		compositionCursor = hxd.Math.iclamp(e.compositionCursor, 0, s.length);
		compositionLength = hxd.Math.iclamp(e.compositionLength, 0, s.length - compositionCursor);
		compositionChanged();
		cursorIndex = getCursorPos(compositionStart() + compositionCursor);
		cursorBlink = 0;
		onCursorChange();
	}

	/** Clears the composition without inserting it; the caret goes back to where it started. **/
	function endComposition() {
		composition = "";
		compositionCursor = 0;
		compositionLength = 0;
		compositionChanged();
		if( cursorIndex >= 0 ) {
			cursorIndex = getCursorPos(compositionStart());
			onCursorChange();
		}
	}

	function compositionChanged() {
		splitLines = null;
		rebuild();
	}

	/** The keys an IME uses while composing (Goal 5): the field acts on none of them then. **/
	function isImeKey( e : hxd.Event ) {
		return switch( e.keyCode ) {
		case K.BACKSPACE, K.DELETE, K.LEFT, K.RIGHT, K.UP, K.DOWN, K.HOME, K.END, K.PGUP, K.PGDOWN,
			K.ENTER, K.NUMPAD_ENTER, K.TAB, K.ESCAPE:
			true;
		case K.Z, K.Y, K.X, K.C, K.V, K.A:
			K.isDown(K.CTRL);
		default:
			false;
		}
	}

	/**
		What typing the character `cc` inserts, or null if it is dropped.
		A single-line field drops control characters; a multi-line one keeps `\n` and turns `\r` (alone or before `\n`) into one `\n`.
		A lone surrogate is always dropped. A font with a `fallback` accepts any other character from 0x20 on but 0x7F;
		one without keeps only the characters it already has.
	**/
	function typedChar( cc : Int ) : Null<String> {
		var afterCR = crFrame == hxd.Timer.frameCount;
		crFrame = -1;
		if( cc == "\r".code || cc == "\n".code ) {
			if( !multiline || (cc == "\n".code && afterCR) ) return null;
			if( cc == "\r".code ) crFrame = hxd.Timer.frameCount;
			return "\n";
		}
		if( cc < 0x20 || cc > 0x10FFFF || (cc >= 0xD800 && cc <= 0xDFFF) ) return null;
		if( font.fallback == null ) {
			if( !font.hasChar(cc) ) return null; // don't allow chars not supported by font
		} else if( cc == 0x7F )
			return null;
		return String.fromCharCode(cc);
	}

	/** `typedChar` over each code point of `s`. **/
	function typedText( s : String ) : String {
		var b = new StringBuf();
		crFrame = -1;
		for( cc in hxd.impl.ImeText.codePoints(s) ) {
			var t = typedChar(cc);
			if( t != null ) b.add(t);
		}
		crFrame = -1;
		return b.toString();
	}

	/**
		How far (local units, downwards) a subclass that scrolls the drawn text vertically has shifted it up.
		Used to place the IME candidate window on the line as shown. 0 by default.
	**/
	function getTextScrollY() : Float return 0.;

	/**
		Tells the window where the caret's line is (window pixels), so the IME opens its candidate list there:
		the field's visible width, one line high, with the caret's x offset inside it. The window only resends a change.
	**/
	function syncTextInputArea() {
		var scrollY = getTextScrollY();
		var scene = getScene();
		var win = hxd.Window.getInstance();
		if( scene == null || win == null || cursorText == null ) return;
		var iw = getInputWidth();
		var w = iw >= 0 ? iw : textWidth;
		var cam = scene.camera;
		var pt = new h2d.col.Point(0, cursorY - scrollY);
		localToGlobal(pt);
		cam.cameraToScreen(pt);
		var x0 = pt.x, y0 = pt.y;
		pt.set(w, cursorY - scrollY + font.lineHeight);
		localToGlobal(pt);
		cam.cameraToScreen(pt);
		var x1 = pt.x, y1 = pt.y;
		pt.set(cursorX - scrollX, cursorY - scrollY);
		localToGlobal(pt);
		cam.cameraToScreen(pt);
		var aw = Math.round(x1 - x0);
		var cursor = hxd.Math.iclamp(Math.round(pt.x - x0), 0, aw);
		win.setTextInputArea(Math.round(x0), Math.round(y0), aw, Math.round(y1 - y0), cursor);
	}

	/** Underlines the composition (1 px), and the IME's selected span in it (2 px), on every line it spans. **/
	function drawComposition( ctx : RenderContext ) {
		if( compositionTile == null ) compositionTile = h2d.Tile.fromColor(0xFFFFFF);
		var pos = compositionStart();
		underline(ctx, pos, pos + composition.length, 1);
		if( compositionLength > 0 )
			underline(ctx, pos + compositionCursor, pos + compositionCursor + compositionLength, 2);
	}

	function underline( ctx : RenderContext, from : Int, to : Int, thickness : Int ) {
		var start = getCursorPos(from);
		var end = getCursorPos(to);
		var lines = getSplitLines();
		var baseLine = font.baseLine > 0 ? font.baseLine : font.lineHeight - thickness - 1;
		var t = compositionTile;
		var lineStart = 0;
		for( i in 0...lines.length ) {
			var line = lines[i];
			var lineEnd = lineStart + line.length - 1; // before the line's \n
			var a = start > lineStart ? start : lineStart;
			var b = end < lineEnd ? end : lineEnd;
			if( b > a ) {
				var x = calcTextWidth(line.substr(0, a - lineStart));
				t.dx = x;
				t.dy = i * font.lineHeight + baseLine + 1;
				t.width = calcTextWidth(line.substr(0, b - lineStart)) - x;
				t.height = thickness;
				emitTile(ctx, t);
			}
			lineStart += line.length;
			if( lineStart >= end ) break;
		}
	}

	/**
		Triggered when a not multiline text input is validated with Enter
	**/
	public dynamic function onSubmit() {
	}

	/**
		Delegate of underlying `Interactive.onOut`.
	**/
	public dynamic function onOut(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onOver`.
	**/
	public dynamic function onOver(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onMove`.
	**/
	public dynamic function onMove(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onClick`.
	**/
	public dynamic function onClick(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onPush`.
	**/
	public dynamic function onPush(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onRelease`.
	**/
	public dynamic function onRelease(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onKeyDown`.
	**/
	public dynamic function onKeyDown(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onKeyUp`.
	**/
	public dynamic function onKeyUp(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onTextInput`.
	**/
	public dynamic function onTextInput(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onTextComposition`, sent before the field updates its `composition`.
	**/
	public dynamic function onTextComposition(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onFocus`.
	**/
	public dynamic function onFocus(e:hxd.Event) {
	}

	/**
		Delegate of underlying `Interactive.onFocusLost`.
	**/
	public dynamic function onFocusLost(e:hxd.Event) {
	}

	/**
		Sent when user modifies TextInput contents.
	**/
	public dynamic function onChange() {
	}

	override function drawRec(ctx:RenderContext) {
		var old = interactive.visible;
		var oldC = interactive.parentContainer;
		// workaround @:bypassAccessor not working by setting parentContainer=null
		// prevent domkit style to be updated
		interactive.parentContainer = null;
		interactive.visible = false;
		interactive.parentContainer = oldC;
		interactive.draw(ctx);
		super.drawRec(ctx);
		interactive.parentContainer = null;
		interactive.visible = old;
		interactive.parentContainer = oldC;
	}

	function get_backgroundColor() return interactive.backgroundColor;
	function set_backgroundColor(v) return interactive.backgroundColor = v;

}