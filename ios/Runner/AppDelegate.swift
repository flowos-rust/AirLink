import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate,
  UIDocumentInteractionControllerDelegate
{
  // A document interaction controller is dismissed as soon as it is released.
  private var documentController: UIDocumentInteractionController?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "AirLinkFiles")
    // Opens or shares a received file in place; the sandbox copy is not moved.
    // Replies false when nothing can preview it, so the UI can say so.
    FlutterMethodChannel(name: "app.airlink.airlink/files", binaryMessenger: registrar.messenger())
      .setMethodCallHandler { [weak self] call, result in
        guard let self,
          let path = (call.arguments as? [String: Any])?["path"] as? String,
          FileManager.default.fileExists(atPath: path),
          let presenter = self.presenter()
        else {
          result(false)
          return
        }
        let url = URL(fileURLWithPath: path)
        switch call.method {
        case "open":
          let controller = UIDocumentInteractionController(url: url)
          controller.delegate = self
          self.documentController = controller
          // Types iOS cannot preview still get the "open in" menu.
          result(
            controller.presentPreview(animated: true)
              || controller.presentOptionsMenu(
                from: presenter.view.bounds, in: presenter.view, animated: true))
        case "share":
          let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
          // Required on iPad, where the sheet is a popover.
          sheet.popoverPresentationController?.sourceView = presenter.view
          sheet.popoverPresentationController?.sourceRect = presenter.view.bounds
          presenter.present(sheet, animated: true)
          result(true)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  func documentInteractionControllerViewControllerForPreview(
    _ controller: UIDocumentInteractionController
  ) -> UIViewController {
    presenter() ?? UIViewController()
  }

  private func presenter() -> UIViewController? {
    let window = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }
      .first { $0.isKeyWindow }
    var controller = window?.rootViewController
    while let presented = controller?.presentedViewController {
      controller = presented
    }
    return controller
  }
}
