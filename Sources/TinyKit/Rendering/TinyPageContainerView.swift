import UIKit

/// Per-page host container that owns a single page's optional native navigation bar
/// alongside its render surface (`NativeRenderSurface` or `SkylineRenderSurface`).
///
/// Keeping navigation chrome per-page inside a fixed full-screen host viewport prevents
/// the outgoing page from jumping upward/downward when transitioning between
/// `navigationStyle: "default"` and `navigationStyle: "custom"` pages.
@MainActor
final class TinyPageContainerView: UIView {
  let contentView: UIView
  private let fallbackSafeAreaTop: CGFloat
  private var nav: NavState
  private var title: String
  private var canBack: Bool
  private var showHome: Bool
  private let onBack: () -> Void
  private let onHome: () -> Void

  private let navBarView = UIView()
  private let hairlineView = UIView()
  private let titleLabel = UILabel()
  private let loadingSpinner = UIActivityIndicatorView(style: .medium)
  private let backButton = UIButton(type: .system)
  private let homeButton = UIButton(type: .system)

  init(
    contentView: UIView,
    safeAreaTop: CGFloat,
    nav: NavState,
    title: String,
    canBack: Bool,
    showHome: Bool = false,
    onBack: @escaping () -> Void,
    onHome: @escaping () -> Void = {}
  ) {
    self.contentView = contentView
    self.fallbackSafeAreaTop = safeAreaTop
    self.nav = nav
    self.title = title
    self.canBack = canBack
    self.showHome = showHome
    self.onBack = onBack
    self.onHome = onHome
    super.init(frame: .zero)

    backgroundColor = .white
    clipsToBounds = true

    contentView.autoresizingMask = []
    addSubview(contentView)

    navBarView.clipsToBounds = true
    addSubview(navBarView)

    hairlineView.backgroundColor = UIColor(white: 0.5, alpha: 0.13)
    navBarView.addSubview(hairlineView)

    titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
    titleLabel.textAlignment = .center
    titleLabel.lineBreakMode = .byTruncatingTail
    navBarView.addSubview(titleLabel)

    loadingSpinner.hidesWhenStopped = true
    loadingSpinner.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)
    navBarView.addSubview(loadingSpinner)

    let symbolConfig = UIImage.SymbolConfiguration(pointSize: 21, weight: .semibold)
    backButton.setImage(UIImage(systemName: "chevron.left", withConfiguration: symbolConfig), for: .normal)
    backButton.addTarget(self, action: #selector(handleBackTap), for: .touchUpInside)
    navBarView.addSubview(backButton)

    let homeSymbolConfig = UIImage.SymbolConfiguration(pointSize: 18, weight: .semibold)
    homeButton.setImage(UIImage(systemName: "house", withConfiguration: homeSymbolConfig), for: .normal)
    homeButton.addTarget(self, action: #selector(handleHomeTap), for: .touchUpInside)
    navBarView.addSubview(homeButton)

    applyNavAppearance(animation: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) is not supported")
  }

  var isCustomNavigation: Bool { nav.custom }

  func setPageBackgroundColor(_ color: UIColor) {
    backgroundColor = color
  }

  func updateNav(
    nav: NavState,
    title: String,
    canBack: Bool,
    showHome: Bool? = nil,
    animation: NavColorAnimation? = nil
  ) {
    let layoutChanged = self.nav.custom != nav.custom
    self.nav = nav
    self.title = title
    self.canBack = canBack
    if let showHome { self.showHome = showHome }
    applyNavAppearance(animation: animation)
    if layoutChanged {
      setNeedsLayout()
      layoutIfNeeded()
    }
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let width = bounds.width
    let height = bounds.height
    guard width > 0, height > 0 else { return }

    if nav.custom {
      navBarView.isHidden = true
      contentView.frame = bounds
      return
    }

    let topInset = max(safeAreaInsets.top, fallbackSafeAreaTop)
    let barHeight: CGFloat = 44
    let navTotalHeight = topInset + barHeight

    navBarView.isHidden = false
    navBarView.frame = CGRect(x: 0, y: 0, width: width, height: navTotalHeight)
    hairlineView.frame = CGRect(x: 0, y: navTotalHeight - 0.5, width: width, height: 0.5)

    backButton.frame = CGRect(x: 8, y: topInset + (barHeight - 34) * 0.5, width: 34, height: 34)
    let homeX: CGFloat = canBack ? 44 : 10
    homeButton.frame = CGRect(x: homeX, y: topInset + (barHeight - 34) * 0.5, width: 34, height: 34)
    let maxTitleWidth = max(0, width - 216)
    if nav.loading {
      let textW = min(maxTitleWidth - 22, ceil(titleLabel.intrinsicContentSize.width))
      let totalW = textW + 22
      let startX = (width - totalW) * 0.5
      loadingSpinner.frame = CGRect(x: startX, y: topInset + (barHeight - 16) * 0.5, width: 16, height: 16)
      titleLabel.frame = CGRect(x: startX + 22, y: topInset, width: max(0, textW), height: barHeight)
    } else {
      titleLabel.frame = CGRect(x: 108, y: topInset, width: maxTitleWidth, height: barHeight)
    }

    contentView.frame = CGRect(
      x: 0,
      y: navTotalHeight,
      width: width,
      height: max(0, height - navTotalHeight)
    )
    bringSubviewToFront(navBarView)
  }

  private func applyNavAppearance(animation: NavColorAnimation?) {
    let foreground: UIColor = nav.textStyle == "white" ? .white : .black
    let targetBg = TinyColorParser.uiColor(fromHex: nav.backgroundColor, fallback: .white)
    titleLabel.text = title
    if nav.loading {
      loadingSpinner.startAnimating()
    } else {
      loadingSpinner.stopAnimating()
    }
    backButton.isHidden = !canBack
    homeButton.isHidden = !showHome
    navBarView.isHidden = nav.custom

    let applyColors = {
      self.navBarView.backgroundColor = targetBg
      self.titleLabel.textColor = foreground
      self.loadingSpinner.color = foreground
      self.backButton.tintColor = foreground
      self.homeButton.tintColor = foreground
    }
    if let animation, animation.durationMs > 0 {
      UIView.animate(
        withDuration: TimeInterval(animation.durationMs) / 1000.0,
        delay: 0,
        options: [animation.uiViewCurveOption, .beginFromCurrentState, .allowUserInteraction],
        animations: applyColors
      )
    } else {
      applyColors()
    }
    setNeedsLayout()
  }

  @objc private func handleBackTap() {
    onBack()
  }

  @objc private func handleHomeTap() {
    onHome()
  }
}
