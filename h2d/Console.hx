package h2d;

import hxd.Key;

/**
	The console argument type.
**/
enum ConsoleArg {
	/**
		An integer parameter.
	**/
	AInt;
	/**
		A floating-point parameter.
	**/
	AFloat;
	/**
		A text string parameter.
	**/
	AString;
	/**
		A boolean parameter. Can be `true`, `false`, `1` or `0`.
	**/
	ABool;
	/**
		A text string parameter with limitation to only accept the specified list values.
	**/
	AEnum( values : Array<String> );
	/**
		An array of remaining arguments.
	**/
	AArray(t: ConsoleArg);
}

/**
	A descriptor for an argument of a console command.
**/
typedef ConsoleArgDesc = {
	/**
		A human-readable argument name.
	**/
	name : String,
	/**
		The type of the argument.
	**/
	t : ConsoleArg,
	/**
		When set, argument is considered optional and command callback will receive `null` if argument was omitted.
		Inserting optional arguments between non-optional arguments leads to an undefined behavior.
	**/
	?opt : Bool,
}

/**
	A simple debug console integration.

	Console can be focused manually through `Console.show` and `Console.hide` methods
	as well as by pressing the key defined by `Console.shortKeyChar`.

	It's possible to log messages to console via `Console.log` method.

	By default comes with 2 commands: `help` and `cls`, which print help message
	describing all commands and clears the console logs respectively.

	To add custom commands, use `Console.add` and `Console.addCommand` methods.
**/
class Console #if !macro extends h2d.Object #end {

	#if !macro
	/**
		The timeout in seconds before log will automatically hide after the last message.
	**/
	public static var HIDE_LOG_TIMEOUT = 3.;

	/**
		The color of the error messages.
	**/
	public static var ERROR_COLOR = 0xC00000;

	/**
		The color of the characters matching the typed command in the suggestions panel.
	**/
	public static var MATCH_COLOR = 0xFFC000;

	/**
		The maximum number of commands listed in the suggestions panel.
	**/
	public static var MAX_SUGGESTIONS = 10;

	/**
		The text character which should be pressed in order to automatically show console input.
	**/
	public var shortKeyChar : Int = "/".code;

	/**
		Provide an auto-complete on Enter/Tab key and command completion hints.
	**/
	public var autoComplete : Bool = true;

	var commands : Map<String, { help : String, args : Array<ConsoleArgDesc>, callb : Dynamic, isHidden : Bool }>;
	var aliases : Map<String, String>;
	var history : Array<String>;
	var historyIndex : Int;
	var curCmd : String;

	var lastLogTime : Float;

	var height : Int;

	var root : h2d.Flow;
	var logFlow : h2d.Flow;
	var logTxt : h2d.HtmlText;
	var logTxtProperties : h2d.Flow.FlowProperties;
	var suggestionsFlow : h2d.Flow;
	var inputFlow : h2d.Flow;
	var input : h2d.TextInput;
	var hint : h2d.Text;

	/**
		Create a new Console instance using the provided font and parent.
		@param font The font to use for console text input and log.
		@param parent An optional parent `h2d.Object` instance to which Console adds itself if set.
	**/
	public function new(font:h2d.Font, ?parent) {
		super(parent);
		history = [];
		historyIndex = -1;

		root = new h2d.Flow(this);
		root.layout = Vertical;

		logFlow = new h2d.Flow(root);
		logFlow.layout = Vertical;
		logFlow.overflow = Hidden;
		logFlow.backgroundTile = h2d.Tile.fromColor(0, 1, 1, 0.25);
		logFlow.paddingLeft = 2;
		logFlow.fillWidth = true;
		logFlow.visible = false;

		logTxt = new h2d.HtmlText(font, logFlow);
		logTxt.dropShadow = { dx : 0, dy : 1, color : 0, alpha : 0.5 };
		logTxtProperties = logFlow.getProperties(logTxt);

		suggestionsFlow = new h2d.Flow(root);
		suggestionsFlow.layout = Vertical;
		suggestionsFlow.backgroundTile = h2d.Tile.fromColor(0, 1, 1, 0.5);
		suggestionsFlow.paddingHorizontal = 2;
		suggestionsFlow.paddingVertical = 1;
		suggestionsFlow.fillWidth = true;
		suggestionsFlow.visible = false;

		inputFlow = new h2d.Flow(root);
		inputFlow.layout = Stack;
		inputFlow.backgroundTile = h2d.Tile.fromColor(0, 1, 1, 0.75);
		inputFlow.paddingHorizontal = 2;
		inputFlow.paddingVertical = 1;
		inputFlow.fillWidth = true;
		inputFlow.visible = false;

		hint = new h2d.Text(font, inputFlow);
		hint.alpha = 0.5;

		input = new h2d.TextInput(font, inputFlow);
		input.onKeyDown = handleKey;
		input.onChange = handleCmdChange;
		input.onFocusLost = function(_) hide();

		resetCommands();
	}

	/**
	 * Reset all commands and aliases to default
	 */
	public function resetCommands() {
		commands = new Map();
		aliases = new Map();
		addCommand("help", "Show help", [ { name : "command", t : AString, opt : true } ], showHelp);
		addCommand("cls", "Clear console", [], function() {
			logTxt.text = "";
		});
		addAlias("?", "help");
	}

	/**
		Add a new command to console.
		@param name Command name.
		@param help Optional command description text.
		@param args An array of command arguments.
		@param isHidden If set, the command can still be run, but it is not listed by the help, the hint and the suggestions.
		@param callb The callback method taking the arguments listed in `args`.
	**/
	public function addCommand( name, ?help, args : Array<ConsoleArgDesc>, isHidden : Bool = false, callb : Dynamic ) {
		commands.set(name, { help : help == null ? "" : help, args : args, callb : callb, isHidden : isHidden });
	}

	#end

	/**
		Add a new command to console. <span class="label">Macro method</span>

		The `callb` method arguments are used to determine console argument type and names. Due to that,
		only the following callback argument types are supported: `Int`, `Float`, `String` and `Bool`.
		Another limitation is that commands added via macro do not contain description.

		For example:
		```haxe
		function addItem(id:Int, ?amount:Int) {
			var item = findItemById(id)
			if (amount == null) amount = 1;
			player.giveItem(item, amount);
			console.log('Added $amount x ${item.name} to player!');
		}
		// Macro call automatically takes addItem arguments.
		console.add("additem", addItem);
		// And is equivalent to using addCommand describing each argument manually:
		console.addCommand("additem", null, [{ name: "id", t: AInt }, { name: "amount", t: AInt, opt: true }], addItem);
		```

		@param name A String expression of the command name.
		@param callb An expression that points at the callback method.
	**/
	public macro function add( ethis, name, callb ) {
		var args = [];
		var et = haxe.macro.Context.typeExpr(callb);
		switch( haxe.macro.Context.follow(et.t) ) {
		case TFun(fargs, _):
			for( a in fargs ) {
				var t = haxe.macro.Context.followWithAbstracts(a.t);
				var tstr = haxe.macro.TypeTools.toString(t);
				var tval = switch( tstr ) {
				case "Int": AInt;
				case "Float": AFloat;
				case "String": AString;
				case "Bool": ABool;
				default: haxe.macro.Context.error("Unsupported parameter type "+tstr+" for argument "+a.name, callb.pos);
				}
				var tname = ""+tval;
				args.push(macro { name : $v{a.name}, t : h2d.Console.ConsoleArg.$tname, opt : $v{a.opt} });
			}
		default:
			haxe.macro.Context.error(haxe.macro.TypeTools.toString(et.t)+" should be a function", callb.pos);
		}
		return macro $ethis.addCommand($name,null,$a{args},false,$callb);
	}

	#if !macro

	/**
		Add an alias to an existing command.
		@param name Command alias.
		@param command Full command name to alias.
	**/
	public function addAlias( name, command ) {
		aliases.set(name, command);
	}

	/**
		Executes `commandLine` the same way the user would execute it.
	**/
	public function runCommand( commandLine : String ) {
		handleCommand(commandLine);
	}

	/**
		Checks if the Console is currently shown.
	**/
	public function isActive() {
		return inputFlow.visible;
	}

	/**
		Hides the Console.
	**/
	public function hide() {
		inputFlow.visible = false;
		suggestionsFlow.visible = false;
		input.text = "";
		hint.text = "";
		input.cursorIndex = -1;
	}

	/**
		Shows and focuses the Console.
	**/
	public function show() {
		inputFlow.visible = true;
		if( logTxt.text != "" ) {
			logFlow.alpha = 1;
			logFlow.visible = true;
		}
		input.focus();
		input.cursorIndex = input.text.length;
		historyIndex = -1;
	}

	/**
		Print to the console log.
		@param text The text to show in the log message.
		@param color Optional custom text color.
	**/
	public function log( text : String, ?color ) {
		if( color == null ) color = input.textColor;
		logTxt.text = logTxt.text + '<font color="#${StringTools.hex(color&0xFFFFFF,6)}">${StringTools.htmlEscape(text)}</font><br/>';
		logFlow.alpha = 1;
		logFlow.visible = true;
		lastLogTime = haxe.Timer.stamp();
	}

	override function sync(ctx:h2d.RenderContext) {
		var scene = ctx.scene;
		if( scene != null ) {
			root.minWidth = root.maxWidth = Std.int(scene.width / 2);
			height = Math.ceil(inputFlow.outerHeight);
			var suggestionsHeight = suggestionsFlow.visible ? suggestionsFlow.outerHeight : 0;
			logFlow.maxHeight = Std.int(scene.height / 3) - height - suggestionsHeight;
			var logOffset = hxd.Math.imin(0, logFlow.maxHeight - Math.ceil(logTxt.textHeight));
			if( logTxtProperties.offsetY != logOffset ) {
				logTxtProperties.offsetY = logOffset;
				logFlow.needReflow = true;
			}
		}
		if( logFlow.visible && !inputFlow.visible && haxe.Timer.stamp() - lastLogTime > HIDE_LOG_TIMEOUT ) {
			logFlow.alpha -= ctx.elapsedTime * 4;
			if( logFlow.alpha <= 0 )
				logFlow.visible = false;
		}
		if( scene != null ) {
			x = 0;
			y = scene.height - root.outerHeight * scaleY;
		}
		super.sync(ctx);
	}

	override function onAdd() {
		super.onAdd();
		@:privateAccess getScene().window.addEventTarget(onEvent);
	}

	override function onRemove() {
		@:privateAccess getScene().window.removeEventTarget(onEvent);
		super.onRemove();
	}

	function onEvent( e : hxd.Event ) {
		switch( e.kind ) {
		case ETextInput:
			if( e.charCode == shortKeyChar && !inputFlow.visible && getScene().getFocus() == null )
				show();
		default:
		}
	}

	function getHelpStr( cmdName : String ) {
		var c = commands.get(cmdName);
		var str = String.fromCharCode(shortKeyChar) + cmdName;
		for( a in aliases.keys() )
			if( aliases.get(a) == cmdName )
				str += "|" + a;
		for( a in c.args ) {
			var astr = a.name;
			switch( a.t ) {
			case AInt, AFloat, AArray(_):
				astr += ":"+a.t.getName().substr(1);
			case AString:
				// nothing
			case AEnum(values):
				astr += "=" + values.join("|");
			case ABool:
				astr += "=0|1";
			}
			str += " " + (a.opt?"["+astr+"]":astr);
		}
		if( c.help != "" )
			str += " : " + c.help;
		return str;
	}

	function showHelp( ?command : String ) {
		var all;
		if( command == null ) {
			all = [];
			for( name => c in commands )
				if( !c.isHidden )
					all.push(name);
			all.sort(Reflect.compare);
			all.remove("help");
			all.push("help");
		} else {
			if( aliases.exists(command) ) command = aliases.get(command);
			if( !commands.exists(command) )
				throw 'Command not found "$command"';
			all = [command];
		}
		for( cmdName in all ) {
			log(getHelpStr(cmdName));
		}
	}

	function getCommandSuggestion(cmd : String) : String {
		var hadShortKey = false;
		if (cmd.charCodeAt(0) == shortKeyChar) {
			hadShortKey = true;
			cmd = cmd.substr(1);
		}
		if (cmd == "") {
			return "";
		}
		var lowCmd = cmd.toLowerCase();

		var closestCommand = "";
		for (command => c in commands) {
			if (c.isHidden)
				continue;
			if (command.toLowerCase().indexOf(lowCmd) == 0) {
				if (closestCommand == "" || closestCommand.length > command.length) {
					closestCommand = command;
				}
			}
		}

		if( aliases.exists(cmd) ) {
			var aliasCommand = commands.get(aliases.get(cmd));
			if( aliasCommand == null || !aliasCommand.isHidden )
				closestCommand = cmd;
		}

		if (hadShortKey && closestCommand != "")
			closestCommand = String.fromCharCode(shortKeyChar) + closestCommand;
		return closestCommand;
	}

	function handleKey( e : hxd.Event ) {
		if( !inputFlow.visible )
			return;
		switch( e.keyCode ) {
		case Key.ENTER, Key.NUMPAD_ENTER:
			var cmd = input.text;
			input.text = "";

			hint.text = "";
			refreshSuggestions();
			if (autoComplete) {
				var suggestion = getCommandSuggestion(cmd);
				if (suggestion != "") {
					cmd = suggestion;
				}
			}

			handleCommand(cmd);
			if( !logFlow.visible ) inputFlow.visible = false;
			e.cancel = true;
			return;
		case Key.TAB:
			if (autoComplete) {
				if (hint.text != "") {
					input.text = hint.text + " ";
					input.cursorIndex = input.text.length;
					refreshSuggestions();
				}
			}
		case Key.ESCAPE:
			hide();
		case Key.UP:
			if(history.length == 0 || historyIndex == 0) return;
			if(historyIndex == -1) {
				curCmd = input.text;
				historyIndex = history.length - 1;
			}
			else {
				var current = history[historyIndex];
				while(current == history[historyIndex] && historyIndex > 0)
					historyIndex--;
			}
			input.text = history[historyIndex];
			input.cursorIndex = input.text.length;
		case Key.DOWN:
			if(input.text == curCmd) return;
			var current = history[historyIndex];
			while(current == history[historyIndex] && historyIndex < history.length - 1)
				historyIndex++;
			if(historyIndex == history.length - 1) {
				input.text = curCmd == null ? "" : curCmd;
				input.cursorIndex = input.text.length;
				historyIndex = -1;
				return;
			}
			input.text = history[historyIndex];
			input.cursorIndex = input.text.length;
		}
	}

	function handleCmdChange() {
		hint.text = autoComplete ? getCommandSuggestion(input.text) : "";
		refreshSuggestions();
	}

	function refreshSuggestions() {
		suggestionsFlow.removeChildren();
		var cmd = input.text;
		if( cmd.charCodeAt(0) == shortKeyChar )
			cmd = cmd.substr(1);
		var suggestions = autoComplete ? getSuggestions(cmd) : [];
		suggestionsFlow.visible = suggestions.length > 0;
		for( command in suggestions ) {
			var text = new h2d.HtmlText(input.font, suggestionsFlow);
			text.text = getSuggestionHtml(command, cmd);
		}
	}

	function getSuggestions( cmd : String ) : Array<String> {
		if( cmd == "" || cmd.indexOf(" ") >= 0 )
			return [];
		var matches = [];
		for( command => c in commands ) {
			if( c.isHidden )
				continue;
			var score = hxd.Search.fuzzyScore(command, cmd);
			if( score >= 0 )
				matches.push({ command : command, score : score });
		}
		matches.sort(function(a, b) {
			if( a.score != b.score )
				return b.score - a.score;
			return Reflect.compare(a.command, b.command);
		});
		var suggestions = [];
		for( match in matches.slice(0, MAX_SUGGESTIONS) )
			suggestions.push(match.command);
		return suggestions;
	}

	function getSuggestionHtml( command : String, cmd : String ) : String {
		var helpStr = ~/\s+/g.replace(getHelpStr(command), " ");
		var positions = hxd.Search.fuzzyMatch(command, cmd);
		var color = StringTools.hex(MATCH_COLOR & 0xFFFFFF, 6);
		var html = "";
		var isInMatch = false;
		for( i in 0...helpStr.length ) {
			var isMatch = positions.indexOf(i - 1) >= 0;
			if( isMatch && !isInMatch )
				html += '<font color="#$color">';
			else if( !isMatch && isInMatch )
				html += "</font>";
			isInMatch = isMatch;
			html += StringTools.htmlEscape(helpStr.charAt(i));
		}
		if( isInMatch )
			html += "</font>";
		return html;
	}

	function handleCommand( command : String ) {
		command = StringTools.trim(command);
		if( command.charCodeAt(0) == shortKeyChar ) command = command.substr(1);
		if( command == "" ) {
			hide();
			return;
		}
		history.push(command);
		historyIndex = -1;

		var args = [];
		var c = '';
		var i = 0;

		function readString(endChar:String) {
			var string = '';

			while (i < command.length) {
				c = command.charAt(++i);
				if (c == endChar) {
					++i;
					return string;
				}
				string += c;
			}

			return null;
		}

		inline function skipSpace() {
			c = command.charAt(i);
			while (c == ' ' || c == '\t') {
				c = command.charAt(++i);
			}
			--i;
		}

		var last = '';
		while (i < command.length) {
			c = command.charAt(i);

			switch (c) {
			case ' ' | '\t':
				skipSpace();

				args.push(last);
				last = '';
			case "'" | '"':
				var string = readString(c);
				if (string == null) {
					log('Bad formated string', ERROR_COLOR);
					return;
				}

				last = string;
				if (i < command.length - 1) {
					args.push(string);
					last = '';
				}

				skipSpace();
			default:
				last += c;
			}

			++i;
		}
		args.push(last);

		var cmdName = args[0];
		if( aliases.exists(cmdName) ) cmdName = aliases.get(cmdName);
		var cmd = commands.get(cmdName);
		if( cmd == null ) {
			log('Unknown command "${cmdName}"',ERROR_COLOR);
			return;
		}

		function parseArgument( v : String, t: ConsoleArg, name : String, loneArg = false ): Dynamic {
			switch( t ) {
			case AInt:
				var i = Std.parseInt(v);
				if( i == null ) {
					log('$v should be Int for argument $name',ERROR_COLOR);
					return null;
				}
				return i;
			case AFloat:
				var f = Std.parseFloat(v);
				if( Math.isNaN(f) ) {
					log('$v should be Float for argument $name',ERROR_COLOR);
					return null;
				}
				return f;
			case ABool:
				switch( v ) {
				case "true", "1": return true;
				case "false", "0": return false;
				default:
					log('$v should be Bool for argument $name',ERROR_COLOR);
					return null;
				}
			case AString:
				// if we take a single string, let's pass the whole args (allows spaces)
				return loneArg ? StringTools.trim(command.substr(args[0].length)) : v;
			case AEnum(values):
				for( v2 in values ) {
					if( v == v2 )
						return v2;
				}
				log('$v should be [${values.join("|")}] for argument $name', ERROR_COLOR);
				return null;
			case AArray(t):
				log('Cannot have nested arrays for argument $name', ERROR_COLOR);
				return null;
			}
		}

		var vargs = new Array<Dynamic>();
		for( i in 0...cmd.args.length ) {
			var a = cmd.args[i];
			switch( a.t ) {
			case AArray(t):
				if (i != cmd.args.length - 1) {
					log('Array ${a.name} should be last argument',ERROR_COLOR);
					return;
				}
				var arr = [];
				for (j in (i + 1)...args.length) {
					var v = args[j];
					var parsed = parseArgument(v, t, a.name);
					if (parsed == null)
						return;
					arr.push(parsed);
				}
				vargs.push(arr);
			default:
				var v = args[i + 1];
				if( v == null ) {
					if( a.opt ) {
						vargs.push(null);
						continue;
					}
					log('Missing argument ${a.name}',ERROR_COLOR);
					return;
				}

				var parsed = parseArgument(v, a.t, a.name, cmd.args.length == 1);
				if (parsed == null)
					return;
				vargs.push(parsed);
			}
		}

		doCall(cmd.callb, vargs);
	}

	function doCall( callb : Dynamic, vargs : Array<Dynamic> ) {
		try {
			Reflect.callMethod(null, callb, vargs);
		} catch( e : String ) {
			log('ERROR $e', ERROR_COLOR);
		}
	}

	#end
}
