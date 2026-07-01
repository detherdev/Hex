import ComposableArchitecture
import Inject
import Sparkle
import AppKit
import SwiftUI

@main
struct HexApp: App {
	static let appStore = Store(initialState: AppFeature.State()) {
		AppFeature()
	}

	@NSApplicationDelegateAdaptor(HexAppDelegate.self) var appDelegate
  
	var body: some Scene {
		// No menu-bar status item (removed the hexagon MenuBarExtra). The app
		// keeps a dock icon (see HexAppDelegate.updateAppMode) so the standard
		// macOS app menu — Settings (⌘,) and Quit (⌘Q) — stays available, and a
		// Settings scene backs ⌘, without any always-on menu-bar icon.
		Settings {
			AppView(store: HexApp.appStore)
		}
		.commands {
			// The Settings scene already provides the standard "Settings…" (⌘,)
			// item, so we only add Check for Updates here to avoid a duplicate.
			CommandGroup(after: .appInfo) {
				CheckForUpdatesView()
			}

			CommandGroup(replacing: .help) {}
		}
	}
}
