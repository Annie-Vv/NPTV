//
//  Color.swift
//  LiquidGlass
//
//  Created by Oren on 11/30/25.
//

import SwiftUI

/// Color constants for LiquidGlass effects.
///
/// These colors are defined in the asset catalog and automatically adapt
/// to light and dark appearance modes.
// NPTV edit: SPM `Bundle.module` asset colours replaced with equivalent
// dynamic code colours (values copied from Resources/Asset.xcassets).
import UIKit

private func lgDynamic(_ light: UIColor, _ dark: UIColor) -> Color {
    Color(UIColor { $0.userInterfaceStyle == .dark ? dark : light })
}

extension Color {
    /// Highlight color used for glass brightness effects.
    static let highlight = lgDynamic(UIColor(displayP3Red: 1, green: 1, blue: 1, alpha: 1), UIColor(displayP3Red: 0, green: 0, blue: 0, alpha: 0.3))
    
    /// Shadow color used for depth and elevation effects.
    static let shadow = lgDynamic(UIColor(displayP3Red: 0, green: 0, blue: 0, alpha: 0.05), UIColor(displayP3Red: 0, green: 0, blue: 0, alpha: 0.1))
    
    /// Stroke color used for glass edge highlighting.
    static let stroke = lgDynamic(UIColor(displayP3Red: 1, green: 1, blue: 1, alpha: 1), UIColor(displayP3Red: 0.557, green: 0.557, blue: 0.575, alpha: 0.2))
}
