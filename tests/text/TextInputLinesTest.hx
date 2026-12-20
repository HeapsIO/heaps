/**
	TextInput keeps its text split into lines between changes: `sync` asks for them on every
	frame, so a field whose text has not changed must not split it again, and a field whose
	text has changed must never be given the lines of an earlier text.
**/
@:access(h2d.Text) @:access(h2d.TextInput) @:access(EmojiTextTest)
class TextInputLinesTest {
	static var failures = 0;

	static function eq<T>( name : String, got : T, exp : T ) {
		if( got != exp ) {
			failures++;
			Sys.println("FAIL " + name + ": got " + got + ", expected " + exp);
		}
	}

	/** Lays the field out, as a frame would. */
	static function settle( ti : h2d.TextInput ) {
		ti.textWidth;
	}

	static function main() {
		// TextInput's cursor tile needs an engine; nothing is drawn
		@:privateAccess {
			var e : h3d.Engine = Type.createEmptyInstance(h3d.Engine);
			var tex : h3d.mat.Texture = Type.createEmptyInstance(h3d.mat.Texture);
			tex.width = tex.height = 1;
			e.textureColorCache = [0xFFFFFF | (255 << 24) => tex, 0x3399FF | (255 << 24) => tex];
			h3d.Engine.CURRENT = e;
		}
		var font = EmojiTextTest.makeFont();

		// a field nobody has typed in: the same lines, frame after frame
		var empty = new h2d.TextInput(font);
		settle(empty);
		var first = empty.getSplitLines();
		eq("empty field keeps its lines", empty.getSplitLines() == first, true);
		eq("empty field is one line", first.length, 1);
		eq("empty field has no length", empty.getTextLength(), 0);

		// a field with text, laid out: the same lines until the text changes
		var ti = new h2d.TextInput(font);
		ti.text = "aa\na";
		settle(ti);
		var lines = ti.getSplitLines();
		eq("two lines", lines.length, 2);
		eq("text length", ti.getTextLength(), 4);
		eq("unchanged text keeps its lines", ti.getSplitLines() == lines, true);

		// changed and asked before it is laid out: the new text's lines
		ti.text = "a";
		eq("changed text, one line", ti.getSplitLines().length, 1);
		eq("changed text, its length", ti.getTextLength(), 1);
		// changed back before it is laid out: not the lines of the text in between
		ti.text = "aa\na";
		eq("text put back, two lines again", ti.getSplitLines().length, 2);
		eq("text put back, its length", ti.getTextLength(), 4);
		eq("text put back, its first line", ti.getSplitLines()[0], "aa\n");
		settle(ti);
		eq("laid out again, two lines", ti.getSplitLines().length, 2);

		// set to what it already shows after a change in between: still kept once laid out
		ti.text = "a";
		ti.text = "aa\na";
		settle(ti);
		var again = ti.getSplitLines();
		eq("same text again keeps its lines", ti.getSplitLines() == again, true);

		// the width it wraps at is part of how it splits
		var wrapped = new h2d.TextInput(font);
		wrapped.multiline = true;
		wrapped.text = "aaa aaa";
		settle(wrapped);
		eq("wide enough, one line", wrapped.getSplitLines().length, 1);
		wrapped.maxWidth = 40;
		eq("too narrow, two lines", wrapped.getSplitLines().length, 2);
		settle(wrapped);
		eq("too narrow and laid out, two lines", wrapped.getSplitLines().length, 2);
		wrapped.maxWidth = 400;
		eq("wide again, one line", wrapped.getSplitLines().length, 1);

		if( failures > 0 ) {
			Sys.println("TextInputLinesTest: " + failures + " failure(s)");
			Sys.exit(1);
		}
		Sys.println("TextInputLinesTest: all passed");
	}
}
