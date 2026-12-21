import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { webview } from '@kit.ArkWeb';
import { Bridge, HOME, ROOT } from '../Bridge';

/** No network fallback. Only the packaged application has access to the native bridge. */
function asset(request: WebResourceRequest): WebResourceResponse {
    const response = new WebResourceResponse();
    const url = request.getRequestMethod() === 'GET' ? request.getRequestUrl() : '';
    let ok = true;
    if (url === HOME) {
        response.setResponseMimeType('text/html');
        response.setResponseData($rawfile('client/index.html'));
    } else if (url === ROOT + 'app.js') {
        response.setResponseMimeType('application/javascript');
        response.setResponseData($rawfile('client/app.js'));
    } else if (url === ROOT + 'app.css') {
        response.setResponseMimeType('text/css');
        response.setResponseData($rawfile('client/app.css'));
    } else if (url === ROOT + 'icon.png') {
        response.setResponseMimeType('image/png');
        response.setResponseData($rawfile('client/icon.png'));
    } else {
        ok = false;
        response.setResponseMimeType('text/plain');
        response.setResponseData('');
    }
    response.setResponseHeader([{ headerKey: 'Cache-Control', headerValue: 'no-store' },
        { headerKey: 'X-Content-Type-Options', headerValue: 'nosniff' }]);
    response.setResponseCode(ok ? 200 : 403);
    response.setReasonMessage(ok ? 'OK' : 'Forbidden');
    response.setResponseEncoding('utf-8');
    response.setResponseIsReady(true);
    return response;
}

@Entry
@Component
struct Index {
    @StorageProp('foldreachActive') @Watch('activityChanged') active: boolean = true;
    private controller: webview.WebviewController = new webview.WebviewController();
    private bridge: Bridge = new Bridge(this.getUIContext().getHostContext() as common.UIAbilityContext, this.controller);

    private selecting: boolean = false;

    private trusted(): boolean {
        try { return this.controller.getUrl() === HOME; } catch (_) { return false; }
    }

    private selectDocument(event: OnShowFileSelectorEvent): boolean {
        if (this.selecting || !this.active || !this.trusted()) {
            event.result.handleFileList([]);
            return true;
        }
        this.selecting = true;
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        const documents = new picker.DocumentViewPicker(context);
        const options = new picker.DocumentSelectOptions();
        options.maxSelectNumber = 1;
        documents.select(options).then((files: Array<string>) => {
            const trusted = this.trusted() && files.length === 1;
            event.result.handleFileList(trusted ? files : []);
        }).catch(() => { event.result.handleFileList([]); })
            .finally(() => { this.selecting = false; });
        return true;
    }

    activityChanged(): void { this.bridge.foreground(this.active); }
    aboutToDisappear(): void { this.bridge.destroy(); }

    build() {
        Stack() {
            Web({ src: HOME, controller: this.controller })
                .width('100%').height('100%')
                .javaScriptAccess(true)
                .fileAccess(false)
                .domStorageAccess(false)
                .mediaPlayGestureAccess(false)
                .javaScriptProxy({ object: this.bridge, name: 'FoldreachNative', methodList: ['postMessage'],
                    controller: this.controller })
                .onShowFileSelector((event: OnShowFileSelectorEvent) => this.selectDocument(event))
                .onScreenCaptureRequest((event: OnScreenCaptureRequestEvent) => {
                    if (this.bridge.allowScreenCapture()) event.handler.grant({ captureMode: WebCaptureMode.HOME_SCREEN });
                    else event.handler.deny();
                })
                .onInterceptRequest((event: OnInterceptRequestEvent) => asset(event.request))
                .onOverrideUrlLoading((request: WebResourceRequest) => request.getRequestUrl() !== HOME)
        }.width('100%').height('100%')
    }
}
