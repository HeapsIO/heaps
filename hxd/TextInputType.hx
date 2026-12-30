package hxd;

/**
	The kind of text a field takes, given to `hxd.Window.startTextInput`. A soft keyboard is set up for it: a
	password keyboard offers no suggestions, learns nothing and capitalizes nothing; an email keyboard has `@`
	to hand and capitalizes nothing. Desktop platforms mostly ignore it.

	The values are SDL3's `SDL_TextInputType`.
**/
enum abstract TextInputType(Int) to Int {
	/** Text, such as a sentence: the keyboard may suggest, correct and capitalize. **/
	var Text = 0;
	/** A person's name: each word capitalized. **/
	var Name = 1;
	var Email = 2;
	var Username = 3;
	/** A password, hidden as it is typed. **/
	var Password = 4;
	/** A password shown as it is typed. **/
	var PasswordVisible = 5;
	var Number = 6;
	/** A PIN, hidden as it is typed. **/
	var NumberPassword = 7;
	/** A PIN shown as it is typed. **/
	var NumberPasswordVisible = 8;

	/**
		Whether a keyboard may suggest and correct words: only in text and names. Corrections in an address, a
		username or a password change what the user meant, and suggestions there teach the keyboard secrets.
	**/
	public function autocorrects() : Bool {
		return this == Text || this == Name;
	}

	public function toString() : String {
		return switch( (cast this : TextInputType) ) {
			case Text: "Text";
			case Name: "Name";
			case Email: "Email";
			case Username: "Username";
			case Password: "Password";
			case PasswordVisible: "PasswordVisible";
			case Number: "Number";
			case NumberPassword: "NumberPassword";
			case NumberPasswordVisible: "NumberPasswordVisible";
			default: 'TextInputType($this)';
		}
	}
}
