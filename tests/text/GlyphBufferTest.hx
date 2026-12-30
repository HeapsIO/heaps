/**
	A text's glyphs go into one buffer of floats, 32 to a glyph. The buffer is given its room
	before the glyphs are added. Left to grow as they arrive it is allocated and copied again
	at every step, about three times its final size in all, and a page of text is thousands
	of glyphs.
**/
@:access(h2d.Tile) @:access(h2d.Text) @:access(h2d.HtmlText) @:access(h2d.TileGroup) @:access(h2d.TileLayerContent) @:access(EmojiTextTest)
class GlyphBufferTest {
	static var failures = 0;

	/** Bytes in the buffer for one glyph: four corners of eight floats. **/
	static inline var GLYPH = 32 * 4;

	static function eq<T>( name : String, got : T, exp : T ) {
		if( got != exp ) {
			failures++;
			Sys.println("FAIL " + name + ": got " + got + ", expected " + exp);
		}
	}

	static function under( name : String, got : Float, limit : Float ) {
		if( !(got < limit) ) {
			failures++;
			Sys.println("FAIL " + name + ": " + got + " bytes allocated, expected under " + limit);
		}
	}

	/** What `f` took from the collected heap, in bytes. **/
	static function allocated( f : Void -> Void ) : Float {
		var before = hl.Gc.stats().totalAllocated;
		f();
		return hl.Gc.stats().totalAllocated - before;
	}

	static function repeat( s : String, n : Int ) : String {
		var b = new StringBuf();
		for( i in 0...n ) b.add(s);
		return b.toString();
	}

	static function main() {
		var font = EmojiTextTest.makeFont();
		var tile = new h2d.Tile(null, 0, 0, 8, 10);

		// making room changes nothing that is there, and adds nothing
		var g = new h2d.TileGroup(tile);
		g.reserve(100);
		eq("room made, no tile added", g.count(), 0);
		g.add(1, 2, tile);
		g.add(3, 4, tile);
		g.reserve(50);
		eq("room made, the tiles kept", g.count(), 2);
		eq("first tile where it was", g.content.tmp[0], 1.);
		eq("second tile where it was", g.content.tmp[32], 3.);
		g.add(5, 6, tile);
		eq("a tile added after the others", g.count(), 3);
		eq("third tile after the second", g.content.tmp[64], 5.);
		eq("third tile's far corner", g.content.tmp[64 + 24], 13.);
		g.reserve(0);
		g.reserve(-3);
		eq("no room asked for, nothing changed", g.count(), 3);

		// tiles that fit the room made take no new buffer
		var n = 2000;
		var full = n * GLYPH;
		var roomy = new h2d.TileGroup(tile);
		roomy.reserve(n);
		var bytes = allocated(function() for( i in 0...n ) roomy.add(i, 0, tile));
		eq("all the tiles added", roomy.count(), n);
		under("tiles added into the room made", bytes, full / 4);

		// a text's glyphs: one buffer, not one for every step of its growth
		var t = new h2d.Text(font);
		t.text = repeat("a", n);
		bytes = allocated(function() t.textWidth);
		eq("text, a glyph for each letter", t.glyphs.count(), n);
		under("text, its glyphs built", bytes, full * 2);

		// the same text built again uses the buffer it has
		t.text = repeat("a", n - 1) + "1";
		bytes = allocated(function() t.textWidth);
		eq("text changed, a glyph for each letter", t.glyphs.count(), n);
		under("text changed, its glyphs built again", bytes, full);

		// marked-up text: each run of text is added to the group of its font
		var h = new h2d.HtmlText(font);
		h.text = "<p>" + repeat("a", n) + "</p>";
		bytes = allocated(function() h.textWidth);
		eq("marked-up text, a glyph for each letter", h.glyphs.count(), n);
		under("marked-up text, its glyphs built", bytes, full * 2);

		// runs in another face go to a group of their own, made as the run is met
		var runs = new h2d.HtmlText(font);
		runs.text = repeat("a", n) + "<b>" + repeat("a", n) + "</b>" + repeat("a", n);
		bytes = allocated(function() runs.textWidth);
		var bold : h2d.TileGroup = null;
		for( e in runs.elements ) {
			var tg = Std.downcast(e, h2d.TileGroup);
			if( tg != null ) bold = tg;
		}
		eq("runs, the plain ones in the text's own group", runs.glyphs.count(), n * 2);
		eq("runs, the bold one in its own", bold == null ? -1 : bold.count(), n);
		under("runs, their glyphs built", bytes, full * 3 * 2);

		if( failures > 0 ) {
			Sys.println("GlyphBufferTest: " + failures + " failure(s)");
			Sys.exit(1);
		}
		Sys.println("GlyphBufferTest: all passed");
	}
}
