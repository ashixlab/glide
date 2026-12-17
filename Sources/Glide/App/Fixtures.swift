import AppKit

/// Fake screens (what Glide would send the model) used by --live-test and --eval.
enum Fixtures {
    static let vscodeScreen = """
    Keyboard focus: textarea "Chat Input" in "Copilot Chat"
    App: Code | Window: "Welcome — untitled folder" at (0,33 1470x923) | Screen: 1470x956 pts
    Elements (ref role "label" ="value" @center [flags]):
    e124 button "Open Quick Access" @736,52
    e125 button "Toggle Chat" @1005,52
    e270 radiobutton "Explorer (⇧⌘E)" ="1" @26,116 [selected]
    e300 statictext "Welcome" @600,200
    e339 textarea "Chat Input" @1200,850 [focused]

    \(AppKnowledge.context(for: NSRunningApplication.current, windowTitle: "").isEmpty ? "" : "")App notes (Code): \(AppKnowledge.notes["com.microsoft.VSCode"]!.replacingOccurrences(of: "\n", with: " "))
    VS Code open folder: ~/Projects/untitled folder
    Menu commands of Code (use act do="menu" path="Menu > Item"):
    File: New Text File ⌘N; New Window ⇧⌘N; Open… ⌘O; Open Folder…; Save ⌘S; Save As… ⇧⌘S; Close Editor ⌘W
    View: Command Palette… ⇧⌘P; Explorer ⇧⌘E; Terminal ⌃`
    """
    static let gridScreen = """
    Windows on screen (front first; target one with window_id):
      W4 Google Chrome "Spotify – Web Player" — bottom_right (735,494 735x462)
      W3 Google Chrome "train ticket from Ghaziabad to Delhi - Google Search" — bottom_left (0,494 735x462)
      W2 Google Chrome "YouTube - Audio playing" — top_right (735,33 735x461)
      W1 Google Chrome "weather - Google Search" — top_left (0,33 735x461)
    Recent requests (oldest first):
      - "four Chrome windows in the corners" → reused an existing window, window moved to top_left, new window…
      - "top left weather, top right YouTube, bottom left train tickets, bottom right Spotify" → loading … in 4 windows
    Keyboard focus: textfield "Address and search bar"
    App: Google Chrome | Window: "Spotify – Web Player" at (735,494 735x462) | Screen: 1470x956 pts
    Elements (ref role "label" ="value" @center [flags]):
    e160 button "Back" @758,558
    e164 textfield "Address and search bar" @1004,558 [focused]
    """
    static let chessScreen = """
    Windows on screen (front first; target one with window_id):
      W1 Chess "Chess" — center (300,100 800x700)
    Keyboard focus: nothing (not a text field: typing without a ref goes nowhere useful)
    App: Chess | Window: "Chess" at (300,100 800x700) | Screen: 1470x956 pts
    Elements (ref role "label" ="value" @center [flags]):
    e1 button "close" @310,110
    e2 group "Board" @700,450
    """
    static let skillScreen = vscodeScreen + """

    Skills that worked before for similar requests (replay exactly with run_skill {id}; faster and reliable):
      S4 in Code for "open the terminal in vs code": menu Terminal > New Terminal
    """
    static let fakeScreenFinder = """
    App: Finder | Window: "Desktop" at (0,25 1440x875) | Screen: 1440x900 pts
    Elements (ref role "label" ="value" @center [flags]):
    e1 button "Back" @20,40
    e2 searchfield "Search" @1300,40
    e3 statictext "Desktop" @100,80
    """

    static let gridSkillScreen = fakeScreenFinder + """

    Skills that worked before for similar requests (replay exactly with run_skill {id}; faster and reliable):
      S7 in Google Chrome for "open four Chrome windows and load YouTube, Spotify, weather and Maps": open_app Google Chrome → window top_left → window top_right → window bottom_left → window bottom_right → open_url https://www.youtube.com → open_url https://open.spotify.com → open_url https://weather.com → open_url https://maps.google.com
    """

    static func screen(_ name: String) -> String {
        switch name {
        case "gridskill": return gridSkillScreen
        case "vscode": return vscodeScreen
        case "grid": return gridScreen
        case "chess": return chessScreen
        case "skill": return skillScreen
        default: return fakeScreenFinder
        }
    }
}
