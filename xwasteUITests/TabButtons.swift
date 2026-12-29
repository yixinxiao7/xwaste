import XCTest

extension XCUIApplication {
    /// The tab button for `label` on either layout. iPad draws its tabs in a
    /// floating top bar that XCUITest does not report as a `TabBar`; the buttons
    /// there are identified by their SF Symbol, which also keeps them apart from
    /// a back button that carries the same label.
    func tabButton(_ label: String) -> XCUIElement {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            return tabBars.buttons[label].firstMatch
        }
        let symbols = ["Shopping List": "cart", "At Home": "house", "Recipes": "book"]
        return buttons.matching(NSPredicate(format: "label == %@ AND identifier == %@",
                                            label, symbols[label] ?? "")).firstMatch
    }
}
