struct PlayerControlTimer {
    enum Menu { case more, filmActions, subtitles }

    private var revision = 0
    var menu: Menu? {
        didSet { if oldValue != menu { restart() } }
    }

    // A nil task ID cancels the countdown. Even a quick open/close gets a new ID.
    var id: Int? { menu == nil ? revision : nil }

    mutating func restart() { revision &+= 1 }
}
