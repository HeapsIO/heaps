package hxd;

class Search {

	/**
		Case insensitive fuzzy match of `query` in `text`: all the `query` characters must be found in `text` in the same order.
		Rewards consecutive characters, word starts and plain substrings, penalizes gaps.
		@returns The match score, higher is better, or -1 if `query` does not match.
	**/
	public static function fuzzyScore( text : String, query : String ) : Int {
		var lowText = text.toLowerCase();
		var lowQuery = query.toLowerCase();
		var score = 0;
		var queryIndex = 0;
		var prevIndex = -1;
		for( idx in 0...lowText.length ) {
			if( queryIndex == lowQuery.length )
				break;
			if( lowText.charCodeAt(idx) != lowQuery.charCodeAt(queryIndex) )
				continue;
			score += 1;
			if( prevIndex >= 0 && idx == prevIndex + 1 )
				score += 5;
			if( prevIndex >= 0 )
				score -= idx - prevIndex - 1;
			if( isWordStart(text, idx) )
				score += 8;
			prevIndex = idx;
			queryIndex++;
		}
		if( queryIndex < lowQuery.length )
			return -1;
		var substringIndex = lowText.indexOf(lowQuery);
		if( substringIndex == 0 )
			score += 30;
		else if( substringIndex > 0 )
			score += 20;
		return hxd.Math.imax(score, 0);
	}

	/**
		Tells if the character at `index` starts a word in `text`: first character, character following a space, `_`, `-` or `.`, or upper case character following a lower case one.
	**/
	public static function isWordStart( text : String, index : Int ) : Bool {
		if( index == 0 )
			return true;
		var prev = text.charCodeAt(index - 1);
		var cur = text.charCodeAt(index);
		if( prev == " ".code || prev == "_".code || prev == "-".code || prev == ".".code )
			return true;
		return prev >= "a".code && prev <= "z".code && cur >= "A".code && cur <= "Z".code;
	}

}
