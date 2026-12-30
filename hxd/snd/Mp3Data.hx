package hxd.snd;

#if hl

private typedef Mp3File = hl.Abstract<"fmt_mp3">;

#end

class Mp3Data extends Data {

	/** What every standard MP3 decoder outputs ahead of the first encoded
	    sample (MDCT overlap): 528 + 1. The encoder's own delay, read from the
	    info tag, comes on top of it. **/
	static inline var DECODER_DELAY = 529;

	/** Decoded samples to drop before the sound starts: the info frame, the
	    encoder's delay and the decoder's. 0 for a file without an info tag,
	    whose silence at either end is then played as it always was. **/
	var skip = 0;
	/** Whether the info tag gave the real length (`samples`), so a loop
	    closes on the last encoded sample rather than on the padding. **/
	var gapless = false;

	#if js
	var buffer : haxe.io.Bytes;
	var onEnd : Void -> Void;
	var fileRate : Int;
	#elseif hl
	var bytes : haxe.io.Bytes;
	var frameOffsets:Array<Int>;
	// Sample count in one frame. After some searching, I couldn't find any mp3 files that contained frames with different Layers (hence - different samples/frame).
	// Simplifies seeking quite a bit if we assume that we won't find any mp3 files with different sampling per frame.
	var samplesPerFrame:Int;
	var reader : Mp3File;
	var frame : haxe.io.Bytes;
	var currentFrame : Int;
	#end

	public function new( bytes : haxe.io.Bytes ) {
		var mp = new format.mp3.Reader(new haxe.io.BytesInput(bytes)).read();
		samples = mp.sampleCount;
		var header = mp.frames[0].header;
		sampleFormat = F32;
		samplingRate = format.mp3.Constants.MPEG.srEnum2Num(header.samplingRate);
		channels = header.channelMode == Mono ? 1 : 2;
		var perFrame = format.mp3.Tools.getSampleCountHdr(header);

		// Sadly mp3 is not meant to perfectly loop: an encoder pads both ends.
		// The Xing/Info frame it writes first says by how much, in the LAME
		// extension's delay/padding field (http://gabriel.mp3-tech.org/mp3infotag.html).
		// That frame decodes to silence itself, and it is found by its tag, not by
		// the encoder's name: ffmpeg's LAME signs it "Lavc", not "LAME".
		var info = infoTag(mp.frames[0].data);
		if( info != null ) {
			skip = perFrame + info.delay + DECODER_DELAY;
			samples -= perFrame + info.delay + info.padding;
			gapless = samples > 0;
			if( !gapless ) {
				skip = 0;
				samples = mp.sampleCount;
			}
		}

		#if js

		var ctx = hxd.snd.webaudio.Context.get();
		if( ctx == null ) return;
		fileRate = samplingRate;
		ctx.decodeAudioData(bytes.getData(), processBuffer);

		var decodedRate = Std.int(ctx.sampleRate);
		samples = Math.ceil(samples * decodedRate / samplingRate);
		samplingRate = decodedRate;

		#elseif hl

		this.bytes = bytes;
		// Re-reading MP3 to find offsets to each frame in file for seeking.
		frameOffsets = new Array();
		samplesPerFrame = perFrame;
		var byteInput = new haxe.io.BytesInput(bytes);
		var reader = new format.mp3.Reader(byteInput);
		var ft;
		var totalSamples : Int = 0;
		while ( (ft = reader.seekFrame()) == FT_MP3 ) {
			var headerPos = byteInput.position - 2; // 0xfff sync
			var header = reader.readFrameHeader();
			if ( header != null && !format.mp3.Tools.isInvalidFrameHeader(header) ) {
				// TODO: Layer I support. Layer I frames contain only 384 frames.
				var len = format.mp3.Tools.getSampleDataSizeHdr(header);
				if ( byteInput.length - byteInput.position >= len ) {
					frameOffsets.push(headerPos);
					totalSamples += format.mp3.Tools.getSampleCountHdr(header);
					byteInput.position += len;
				}
			}
		}
		// What the frames really decode to bounds what can be played.
		if ( skip + samples > totalSamples ) samples = totalSamples - skip;

		// One frame's worth: 1152 samples at 32-48 kHz (MPEG-1), but 576 at
		// 16-24 kHz (MPEG-2), which a 1152 buffer would read past the end of.
		this.frame = haxe.io.Bytes.alloc(samplesPerFrame * channels * 4); // F32
		this.currentFrame = -1;
		this.reader = mp3_open();

		#end
	}

	/** The encoder delay and end padding an info tag records, in samples, or
	    null when the first frame carries no Xing/Info tag with a LAME extension. **/
	static function infoTag( data : haxe.io.Bytes ) : Null<{ delay : Int, padding : Int }> {
		// The tag sits right after the side information: 9 to 32 bytes in.
		var tag = -1;
		var limit = data.length - 8;
		if( limit > 40 ) limit = 40;
		for( i in 0...limit ) {
			// Bytes, not getString: an MP3 opens on FF Fx, which is not UTF-8,
			// and decoding it throws on js.
			var x = data.get(i), n = data.get(i + 1), g = data.get(i + 2), t = data.get(i + 3);
			if( (x == "X".code && n == "i".code && g == "n".code && t == "g".code)
				|| (x == "I".code && n == "n".code && g == "f".code && t == "o".code) ) {
				tag = i;
				break;
			}
		}
		if( tag < 0 ) return null;
		var flags = (data.get(tag + 4) << 24) | (data.get(tag + 5) << 16) | (data.get(tag + 6) << 8) | data.get(tag + 7);
		var p = tag + 8;
		if( flags & 1 != 0 ) p += 4;   // frame count
		if( flags & 2 != 0 ) p += 4;   // byte count
		if( flags & 4 != 0 ) p += 100; // seek table
		if( flags & 8 != 0 ) p += 4;   // quality
		// The LAME extension: a 9-byte encoder name, then 12 bytes, then the
		// delay and padding as two 12-bit numbers.
		if( p + 24 > data.length ) return null;
		var v = (data.get(p + 21) << 16) | (data.get(p + 22) << 8) | data.get(p + 23);
		var delay = v >> 12, padding = v & 0xFFF;
		if( delay == 0 && padding == 0 ) return null; // an extension with nothing in it
		return { delay : delay, padding : padding };
	}


	#if js

	override function isLoading() {
		return buffer == null;
	}

	override public function load(onEnd:Void->Void) {
		if( buffer != null ) onEnd() else this.onEnd = onEnd;
	}

	function processBuffer( buf : js.html.audio.AudioBuffer ) {
		// Some browsers drop the encoder's padding as they decode, some keep it.
		// What is longer than the priming plus the real length still has it.
		var start = 0, count = buf.length;
		if( gapless ) {
			var lead = Math.round(skip * buf.sampleRate / fileRate);
			if( buf.length >= lead + samples ) start = lead;
			if( count - start > samples ) count = samples;
			else count -= start;
		}
		samples = count;

		var left = buf.getChannelData(0).subarray(start, start + count);
		if( channels == 1 ) {
			buffer = haxe.io.Bytes.ofData(new hxd.impl.TypedArray.Float32Array(left).buffer);
		} else {
			var right = buf.numberOfChannels < 2 ? left : buf.getChannelData(1).subarray(start, start + count);
			var join = new hxd.impl.TypedArray.Float32Array(count * 2);
			var w = 0;
			for( i in 0...count ) {
				join[w++] = left[i];
				join[w++] = right[i];
			}
			buffer = haxe.io.Bytes.ofData(join.buffer);
		}
		if( onEnd != null ) {
			onEnd();
			onEnd = null;
		}
	}
	#end

	override function decodeBuffer(out:haxe.io.Bytes, outPos:Int, sampleStart:Int, sampleCount:Int) {
		#if js
		if( buffer == null ) {
			// not yet available : fill with blanks
			out.fill(outPos, sampleCount * 4 * channels, 0);
		} else {
			out.blit(outPos, buffer, sampleStart * 4 * channels, sampleCount * 4 * channels);
		}
		#elseif hl
		// Positions are in the sound; the frames hold the priming ahead of it.
		var pos = sampleStart + skip;
		var stride = 4 * channels;
		while ( sampleCount > 0 ) {
			var f = Std.int(pos / samplesPerFrame);
			var inFrame = pos - f * samplesPerFrame;
			var n = samplesPerFrame - inFrame;
			if ( n > sampleCount ) n = sampleCount;
			if ( f < frameOffsets.length ) {
				if ( f != currentFrame ) seekFrame(f);
				out.blit(outPos, frame, inFrame * stride, n * stride);
			} else {
				out.fill(outPos, n * stride, 0);
			}
			outPos += n * stride;
			pos += n;
			sampleCount -= n;
		}
		#else
		throw "MP3 decoding is not available for this platform";
		#end
	}

	#if hl

	/** Frames decoded and thrown away ahead of a jump: a frame's data may begin
	    up to 511 bytes back in the frames before it (the bit reservoir), and its
	    first half is overlapped with the previous frame's last. 8 covers the
	    reservoir at any bit rate down to 32 kbit/s at 48 kHz. **/
	static inline var PREROLL = 8;

	function seekFrame( to : Int ) {
		if ( to != currentFrame + 1 ) {
			// A jump — the first read, or a loop going round: the decoder still
			// holds another frame's reservoir and overlap, so the frame jumped to
			// would decode as noise. Prime it on the frames before.
			for ( f in (to > PREROLL ? to - PREROLL : 0)...to )
				mp3_decode_frame(reader, bytes, bytes.length, frameOffsets[f], frame, frame.length, 0);
		}
		currentFrame = to;
		mp3_decode_frame(reader, bytes, bytes.length, frameOffsets[to], frame, frame.length, 0);
	}

	@:hlNative("fmt", "mp3_open") static function mp3_open() : Mp3File {
		return null;
	}

	@:hlNative("fmt", "mp3_decode_frame") static function mp3_decode_frame( o : Mp3File, bytes : hl.Bytes, size : Int, position : Int, output : hl.Bytes, outputSize : Int, offset : Int ) : Int {
		return 0;
	}

	#end

}
