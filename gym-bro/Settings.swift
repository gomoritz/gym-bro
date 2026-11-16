//
//  Settings.swift
//  gym-bro
//
//  Created by Moritz Goessl on 13.01.26.
//

import Foundation
import SwiftUI

@Observable
class Settings {
    var defaultRestTimerDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(defaultRestTimerDuration, forKey: "defaultRestTimerDuration")
        }
    }

    var defaultTransitionTimerDuration: TimeInterval {
        didSet {
            UserDefaults.standard.set(defaultTransitionTimerDuration, forKey: "defaultTransitionTimerDuration")
        }
    }

    /// Opens the study app's flashcard session (studium://sitzung) whenever a rest timer starts.
    var openFlashcardsOnRest: Bool {
        didSet {
            UserDefaults.standard.set(openFlashcardsOnRest, forKey: "openFlashcardsOnRest")
        }
    }

    init() {
        self.defaultRestTimerDuration = UserDefaults.standard.object(forKey: "defaultRestTimerDuration") as? TimeInterval ?? Constants.Timer.defaultRestDuration
        self.defaultTransitionTimerDuration = UserDefaults.standard.object(forKey: "defaultTransitionTimerDuration") as? TimeInterval ?? Constants.Timer.defaultTransitionDuration
        self.openFlashcardsOnRest = UserDefaults.standard.bool(forKey: "openFlashcardsOnRest")
    }
}
