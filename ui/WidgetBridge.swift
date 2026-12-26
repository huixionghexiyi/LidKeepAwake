import WidgetKit

@_cdecl("ReloadAllWidgets")
public func ReloadAllWidgets() {
    WidgetCenter.shared.reloadAllTimelines()
}
