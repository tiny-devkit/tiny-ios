import Foundation
import UIKit

/// Page-shell behavior & appearance resolved from `app.json.window` + `page.json`,
/// plus dynamic runtime overrides (`wx.setBackgroundColor`, `wx.setBackgroundTextStyle`,
/// `<page-meta>`).
struct PageShellConfig: Equatable {
  var enablePullDownRefresh: Bool = false
  var onReachBottomDistance: CGFloat = 50
  var disableScroll: Bool = false
  var backgroundColor: String = "#ffffff"
  var backgroundColorTop: String = "#ffffff"
  var backgroundColorBottom: String = "#ffffff"
  var backgroundTextStyle: String = "dark"
  var pageOrientation: String = "portrait"
  var homeButton: Bool?
}

/// Optional transition animation for `wx.setNavigationBarColor` and `<navigation-bar>`.
struct NavColorAnimation: Equatable {
  let durationMs: Int
  let timingFunc: String

  var uiViewCurveOption: UIView.AnimationOptions {
    switch timingFunc {
    case "easeIn": return .curveEaseIn
    case "easeOut": return .curveEaseOut
    case "easeInOut": return .curveEaseInOut
    default: return .curveLinear
    }
  }
}

enum TinyColorParser {
  static func uiColor(fromHex raw: String, fallback: UIColor = .white) -> UIColor {
    let (r, g, b, a) = rgbaBytes(fromHex: raw, fallback: fallbackRGBA(fallback))
    return UIColor(
      red: CGFloat(r) / 255.0,
      green: CGFloat(g) / 255.0,
      blue: CGFloat(b) / 255.0,
      alpha: CGFloat(a) / 255.0
    )
  }

  static func rgbaBytes(
    fromHex raw: String,
    fallback: (UInt8, UInt8, UInt8, UInt8) = (255, 255, 255, 255)
  ) -> (UInt8, UInt8, UInt8, UInt8) {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "#", with: "")
    guard !cleaned.isEmpty else { return fallback }
    var value: UInt64 = 0
    guard Scanner(string: cleaned).scanHexInt64(&value) else { return fallback }
    switch cleaned.count {
    case 3:
      let r = UInt8(((value >> 8) & 0xF) * 17)
      let g = UInt8(((value >> 4) & 0xF) * 17)
      let b = UInt8((value & 0xF) * 17)
      return (r, g, b, 255)
    case 6:
      let r = UInt8((value >> 16) & 0xFF)
      let g = UInt8((value >> 8) & 0xFF)
      let b = UInt8(value & 0xFF)
      return (r, g, b, 255)
    case 8:
      let a = UInt8((value >> 24) & 0xFF)
      let r = UInt8((value >> 16) & 0xFF)
      let g = UInt8((value >> 8) & 0xFF)
      let b = UInt8(value & 0xFF)
      return (r, g, b, a)
    default:
      return fallback
    }
  }

  private static func fallbackRGBA(_ color: UIColor) -> (UInt8, UInt8, UInt8, UInt8) {
    var r: CGFloat = 1
    var g: CGFloat = 1
    var b: CGFloat = 1
    var a: CGFloat = 1
    color.getRed(&r, green: &g, blue: &b, alpha: &a)
    return (
      UInt8(max(0, min(255, Int((r * 255).rounded())))),
      UInt8(max(0, min(255, Int((g * 255).rounded())))),
      UInt8(max(0, min(255, Int((b * 255).rounded())))),
      UInt8(max(0, min(255, Int((a * 255).rounded()))))
    )
  }
}

/// Coordinates active mini-program `pageOrientation` (`portrait` / `landscape` / `auto`)
/// with the host `UIApplicationDelegate` and `UIWindowScene`.
@MainActor
public final class TinyOrientationManager {
  public static var allowedOrientations: UIInterfaceOrientationMask = .portrait

  public static func apply(orientation: String) {
    let nextMask: UIInterfaceOrientationMask
    switch orientation.lowercased() {
    case "landscape":
      nextMask = .landscape
    case "auto":
      nextMask = .allButUpsideDown
    default:
      nextMask = .portrait
    }
    guard nextMask != allowedOrientations else { return }
    allowedOrientations = nextMask

    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      for window in windowScene.windows {
        window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
      }
      if #available(iOS 16.0, *) {
        let prefs = UIWindowScene.GeometryPreferences.iOS(interfaceOrientations: nextMask)
        windowScene.requestGeometryUpdate(prefs) { _ in }
      }
    }
  }
}

/// WeChat-style 3-dot pull-down refresh header view for iOS `WKWebView`.
///
/// Renders `backgroundColorTop` and three spreading/pulsing dots (`dark` or `light`),
/// avoiding `UIRefreshControl` visibility quirks inside `WKWebView.scrollView`.
@MainActor
final class TinyPullDownRefreshHeaderView: UIView {
  static let threshold: CGFloat = 54

  private var dotColor: UIColor = UIColor(white: 0.4, alpha: 1)
  private var isLightStyle = false
  private var pullHeight: CGFloat = 0
  private var isRefreshing = false
  private var blinkPhase: CGFloat = 0
  private var blinkStart: CFTimeInterval = 0
  private var displayLink: CADisplayLink?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    clipsToBounds = true
    isOpaque = false
    backgroundColor = .white
    isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  func configure(backdropColor: UIColor, lightDots: Bool) {
    backgroundColor = backdropColor
    isLightStyle = lightDots
    dotColor = lightDots ? .white : UIColor(white: 0.4, alpha: 1)
    setNeedsDisplay()
  }

  func update(pullHeight: CGFloat, refreshing: Bool) {
    let clamped = max(0, pullHeight)
    let stateChanged = (refreshing != isRefreshing)
    self.pullHeight = clamped
    self.isRefreshing = refreshing
    isHidden = clamped <= 0.5 && !refreshing
    if stateChanged {
      if refreshing {
        startBlink()
      } else {
        stopBlink()
      }
    }
    setNeedsDisplay()
  }

  func releaseResources() {
    stopBlink()
  }

  private func startBlink() {
    stopBlink()
    blinkStart = CACurrentMediaTime()
    let link = CADisplayLink(target: self, selector: #selector(handleBlinkTick))
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  private func stopBlink() {
    displayLink?.invalidate()
    displayLink = nil
    blinkPhase = 0
  }

  @objc private func handleBlinkTick() {
    guard isRefreshing else {
      stopBlink()
      return
    }
    let elapsed = CACurrentMediaTime() - blinkStart
    blinkPhase = CGFloat(elapsed.truncatingRemainder(dividingBy: 0.9) / 0.9)
    setNeedsDisplay()
  }

  override func draw(_ rect: CGRect) {
    super.draw(rect)
    guard pullHeight > 6 else { return }
    guard let ctx = UIGraphicsGetCurrentContext() else { return }

    let dotRadius: CGFloat = 3.5
    let progress = min(1, max(0, (pullHeight - 14) / (Self.threshold - 14)))
    let spread: CGFloat = isRefreshing ? 13 : (13 * progress)
    let centerX = bounds.width * 0.5
    let centerY = pullHeight - min(pullHeight * 0.5, Self.threshold * 0.5)
    let offsets: [CGFloat] = [-spread, 0, spread]

    for (index, dx) in offsets.enumerated() {
      let alpha: CGFloat
      if isRefreshing {
        let wave = sin(Double(blinkPhase) * 2.0 * Double.pi - Double(index) * 1.1)
        alpha = CGFloat(min(1.0, max(0.25, 0.30 + 0.65 * ((wave + 1.0) * 0.5))))
      } else {
        let fade = min(1, max(0, pullHeight / 24))
        alpha = (isLightStyle ? 0.65 : 0.40) * fade
      }
      ctx.setFillColor(dotColor.withAlphaComponent(alpha).cgColor)
      let dotRect = CGRect(
        x: centerX + dx - dotRadius,
        y: centerY - dotRadius,
        width: dotRadius * 2,
        height: dotRadius * 2
      )
      ctx.fillEllipse(in: dotRect)
    }
  }
}
