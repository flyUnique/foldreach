import { fileIo, picker } from '@kit.CoreFileKit';
import { SaveJob } from './storage/SaveJob';
import { abilityAccessCtrl, bundleManager, common } from '@kit.AbilityKit';
import { connection } from '@kit.NetworkKit';
import { Axis, Button, inputEventClient, KeyCode } from '@kit.InputKit';
import { display } from '@kit.ArkUI';
import { util } from '@kit.ArkTS';
import { BusinessError, deviceInfo, power, screenLock } from '@kit.BasicServicesKit';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import { webview } from '@kit.ArkWeb';
import { DeviceStore } from './storage/DeviceStore';
import { Transport } from './network/Transport';

export const ROOT = 'https://app.foldreach.invalid/';
export const HOME = ROOT + 'index.html';

interface Route {
    kind: string;
    address: string;
}

interface Request {
    id: string;
    op: string;
    socket: string;
    route: Route;
    book: string;
    previous: number;
    data: string;
    fileID: string;
    name: string;
    offset: number;
    size: number;
    session: string;
    control: boolean;
    index: number;
    displays: boolean;
    audio: boolean;
    input: InputPayload;
}

interface Info {
    platform: string;
    host: boolean;
    unlocked: boolean;
    canControl: boolean;
    camera: boolean;
    addresses: string[];
}

interface HostMedia {
    width: number;
    height: number;
    count: number;
    loopback: boolean;
    scaleFactor: number;
}

interface PointerInput {
    _0: string;
    _1: number;
    _2: number;
}

interface ScrollInput {
    _0: number;
}

interface KeyInput {
    _0: number;
    _1: boolean;
    _2: number;
}

interface TextInput {
    _0: string;
}

interface InputPayload {
    pointer?: PointerInput;
    scroll?: ScrollInput;
    key?: KeyInput;
    text?: TextInput;
}

interface TextKey {
    key: KeyCode;
    shift: boolean;
}

type Value = Info | HostMedia | string | boolean | null;

interface Reply {
    topic?: string;
    id?: string;
    ok?: boolean;
    value?: Value;
    reason?: string;
}

function canScan(): boolean {
    return deviceInfo.deviceType !== '2in1' && canIUse('SystemCapability.Multimedia.Scan.ScanBarcode');
}

interface HostSession {
    id: string;
    displayID: number;
    displayIndex: number;
    width: number;
    height: number;
    active: boolean;
    control: boolean;
    mouse?: inputEventClient.MouseController;
    keyboard?: inputEventClient.KeyboardController;
    buttons: Set<Button>;
    keys: Set<KeyCode>;
    inputQueue: Promise<void>;
}

const CONTROL_PERMISSION = 'ohos.permission.CONTROL_DEVICE';

function sessionID(value: string): boolean {
    return /^[0-9a-f]{32}$/.test(value);
}

function keyCode(value: number): KeyCode | undefined {
    const map: Record<number, KeyCode> = {
        0: KeyCode.KEYCODE_A, 1: KeyCode.KEYCODE_S, 2: KeyCode.KEYCODE_D, 3: KeyCode.KEYCODE_F,
        4: KeyCode.KEYCODE_H, 5: KeyCode.KEYCODE_G, 6: KeyCode.KEYCODE_Z, 7: KeyCode.KEYCODE_X,
        8: KeyCode.KEYCODE_C, 9: KeyCode.KEYCODE_V, 11: KeyCode.KEYCODE_B, 12: KeyCode.KEYCODE_Q,
        13: KeyCode.KEYCODE_W, 14: KeyCode.KEYCODE_E, 15: KeyCode.KEYCODE_R, 16: KeyCode.KEYCODE_Y,
        17: KeyCode.KEYCODE_T, 18: KeyCode.KEYCODE_1, 19: KeyCode.KEYCODE_2, 20: KeyCode.KEYCODE_3,
        21: KeyCode.KEYCODE_4, 22: KeyCode.KEYCODE_6, 23: KeyCode.KEYCODE_5, 24: KeyCode.KEYCODE_EQUALS,
        25: KeyCode.KEYCODE_9, 26: KeyCode.KEYCODE_7, 27: KeyCode.KEYCODE_MINUS, 28: KeyCode.KEYCODE_8,
        29: KeyCode.KEYCODE_0, 30: KeyCode.KEYCODE_RIGHT_BRACKET, 31: KeyCode.KEYCODE_O,
        32: KeyCode.KEYCODE_U, 33: KeyCode.KEYCODE_LEFT_BRACKET, 34: KeyCode.KEYCODE_I, 35: KeyCode.KEYCODE_P,
        36: KeyCode.KEYCODE_ENTER, 37: KeyCode.KEYCODE_L, 38: KeyCode.KEYCODE_J, 39: KeyCode.KEYCODE_APOSTROPHE,
        40: KeyCode.KEYCODE_K, 41: KeyCode.KEYCODE_SEMICOLON, 42: KeyCode.KEYCODE_BACKSLASH,
        43: KeyCode.KEYCODE_COMMA, 44: KeyCode.KEYCODE_SLASH, 45: KeyCode.KEYCODE_N, 46: KeyCode.KEYCODE_M,
        47: KeyCode.KEYCODE_PERIOD, 48: KeyCode.KEYCODE_TAB, 49: KeyCode.KEYCODE_SPACE,
        50: KeyCode.KEYCODE_GRAVE, 51: KeyCode.KEYCODE_DEL, 53: KeyCode.KEYCODE_ESCAPE,
        54: KeyCode.KEYCODE_META_RIGHT, 55: KeyCode.KEYCODE_META_LEFT, 56: KeyCode.KEYCODE_SHIFT_LEFT,
        57: KeyCode.KEYCODE_CAPS_LOCK, 58: KeyCode.KEYCODE_ALT_LEFT, 59: KeyCode.KEYCODE_CTRL_LEFT,
        60: KeyCode.KEYCODE_SHIFT_RIGHT, 61: KeyCode.KEYCODE_ALT_RIGHT, 62: KeyCode.KEYCODE_CTRL_RIGHT,
        65: KeyCode.KEYCODE_NUMPAD_DOT, 67: KeyCode.KEYCODE_NUMPAD_MULTIPLY, 69: KeyCode.KEYCODE_NUMPAD_ADD,
        71: KeyCode.KEYCODE_NUM_LOCK, 75: KeyCode.KEYCODE_NUMPAD_DIVIDE, 76: KeyCode.KEYCODE_NUMPAD_ENTER,
        78: KeyCode.KEYCODE_NUMPAD_SUBTRACT, 81: KeyCode.KEYCODE_NUMPAD_EQUALS, 82: KeyCode.KEYCODE_NUMPAD_0,
        83: KeyCode.KEYCODE_NUMPAD_1, 84: KeyCode.KEYCODE_NUMPAD_2, 85: KeyCode.KEYCODE_NUMPAD_3,
        86: KeyCode.KEYCODE_NUMPAD_4, 87: KeyCode.KEYCODE_NUMPAD_5, 88: KeyCode.KEYCODE_NUMPAD_6,
        89: KeyCode.KEYCODE_NUMPAD_7, 91: KeyCode.KEYCODE_NUMPAD_8, 92: KeyCode.KEYCODE_NUMPAD_9,
        96: KeyCode.KEYCODE_F5, 97: KeyCode.KEYCODE_F6, 98: KeyCode.KEYCODE_F7, 99: KeyCode.KEYCODE_F3,
        100: KeyCode.KEYCODE_F8, 101: KeyCode.KEYCODE_F9, 103: KeyCode.KEYCODE_F11,
        109: KeyCode.KEYCODE_F10, 111: KeyCode.KEYCODE_F12, 114: KeyCode.KEYCODE_INSERT,
        115: KeyCode.KEYCODE_HOME, 116: KeyCode.KEYCODE_PAGE_UP, 117: KeyCode.KEYCODE_FORWARD_DEL,
        118: KeyCode.KEYCODE_F4, 119: KeyCode.KEYCODE_MOVE_END, 120: KeyCode.KEYCODE_F2,
        121: KeyCode.KEYCODE_PAGE_DOWN, 122: KeyCode.KEYCODE_F1, 123: KeyCode.KEYCODE_DPAD_LEFT,
        124: KeyCode.KEYCODE_DPAD_RIGHT, 125: KeyCode.KEYCODE_DPAD_DOWN, 126: KeyCode.KEYCODE_DPAD_UP
    };
    return map[value];
}

function textKeyValue(key: KeyCode, shift: boolean): TextKey {
    return {key: key, shift: shift};
}

const LETTER_KEYS: KeyCode[] = [
    KeyCode.KEYCODE_A, KeyCode.KEYCODE_B, KeyCode.KEYCODE_C, KeyCode.KEYCODE_D, KeyCode.KEYCODE_E,
    KeyCode.KEYCODE_F, KeyCode.KEYCODE_G, KeyCode.KEYCODE_H, KeyCode.KEYCODE_I, KeyCode.KEYCODE_J,
    KeyCode.KEYCODE_K, KeyCode.KEYCODE_L, KeyCode.KEYCODE_M, KeyCode.KEYCODE_N, KeyCode.KEYCODE_O,
    KeyCode.KEYCODE_P, KeyCode.KEYCODE_Q, KeyCode.KEYCODE_R, KeyCode.KEYCODE_S, KeyCode.KEYCODE_T,
    KeyCode.KEYCODE_U, KeyCode.KEYCODE_V, KeyCode.KEYCODE_W, KeyCode.KEYCODE_X, KeyCode.KEYCODE_Y,
    KeyCode.KEYCODE_Z
];

const DIGIT_KEYS: KeyCode[] = [
    KeyCode.KEYCODE_0, KeyCode.KEYCODE_1, KeyCode.KEYCODE_2, KeyCode.KEYCODE_3, KeyCode.KEYCODE_4,
    KeyCode.KEYCODE_5, KeyCode.KEYCODE_6, KeyCode.KEYCODE_7, KeyCode.KEYCODE_8, KeyCode.KEYCODE_9
];

function textKey(value: string): TextKey | undefined {
    if (/^[a-zA-Z]$/.test(value)) {
        const index = value.toLowerCase().charCodeAt(0) - 'a'.charCodeAt(0);
        return textKeyValue(LETTER_KEYS[index], value !== value.toLowerCase());
    }
    if (/^[0-9]$/.test(value)) return textKeyValue(DIGIT_KEYS[value.charCodeAt(0) - '0'.charCodeAt(0)], false);
    switch (value) {
        case '!': return textKeyValue(KeyCode.KEYCODE_1, true);
        case '@': return textKeyValue(KeyCode.KEYCODE_2, true);
        case '#': return textKeyValue(KeyCode.KEYCODE_3, true);
        case '$': return textKeyValue(KeyCode.KEYCODE_4, true);
        case '%': return textKeyValue(KeyCode.KEYCODE_5, true);
        case '^': return textKeyValue(KeyCode.KEYCODE_6, true);
        case '&': return textKeyValue(KeyCode.KEYCODE_7, true);
        case '*': return textKeyValue(KeyCode.KEYCODE_8, true);
        case '(': return textKeyValue(KeyCode.KEYCODE_9, true);
        case ')': return textKeyValue(KeyCode.KEYCODE_0, true);
        case '_': return textKeyValue(KeyCode.KEYCODE_MINUS, true);
        case '+': return textKeyValue(KeyCode.KEYCODE_EQUALS, true);
        case '{': return textKeyValue(KeyCode.KEYCODE_LEFT_BRACKET, true);
        case '}': return textKeyValue(KeyCode.KEYCODE_RIGHT_BRACKET, true);
        case ':': return textKeyValue(KeyCode.KEYCODE_SEMICOLON, true);
        case '"': return textKeyValue(KeyCode.KEYCODE_APOSTROPHE, true);
        case '<': return textKeyValue(KeyCode.KEYCODE_COMMA, true);
        case '>': return textKeyValue(KeyCode.KEYCODE_PERIOD, true);
        case '?': return textKeyValue(KeyCode.KEYCODE_SLASH, true);
        case '|': return textKeyValue(KeyCode.KEYCODE_BACKSLASH, true);
        case '~': return textKeyValue(KeyCode.KEYCODE_GRAVE, true);
        case '-': return textKeyValue(KeyCode.KEYCODE_MINUS, false);
        case '=': return textKeyValue(KeyCode.KEYCODE_EQUALS, false);
        case '[': return textKeyValue(KeyCode.KEYCODE_LEFT_BRACKET, false);
        case ']': return textKeyValue(KeyCode.KEYCODE_RIGHT_BRACKET, false);
        case ';': return textKeyValue(KeyCode.KEYCODE_SEMICOLON, false);
        case "'": return textKeyValue(KeyCode.KEYCODE_APOSTROPHE, false);
        case ',': return textKeyValue(KeyCode.KEYCODE_COMMA, false);
        case '.': return textKeyValue(KeyCode.KEYCODE_PERIOD, false);
        case '/': return textKeyValue(KeyCode.KEYCODE_SLASH, false);
        case '\\': return textKeyValue(KeyCode.KEYCODE_BACKSLASH, false);
        case '`': return textKeyValue(KeyCode.KEYCODE_GRAVE, false);
        case ' ': return textKeyValue(KeyCode.KEYCODE_SPACE, false);
        case '\n':
        case '\r': return textKeyValue(KeyCode.KEYCODE_ENTER, false);
        case '\t': return textKeyValue(KeyCode.KEYCODE_TAB, false);
        case '\b': return textKeyValue(KeyCode.KEYCODE_DEL, false);
        default: return undefined;
    }
}

/** Only postMessage is exposed to the bundled client. Replies contain base64-encoded JSON, never code. */
export class Bridge {
    private context: common.UIAbilityContext;
    private controller: webview.WebviewController;
    private store: DeviceStore;
    private encoder: util.TextEncoder = new util.TextEncoder();
    private codec: util.Base64Helper = new util.Base64Helper();
    private connections: Map<string, Transport> = new Map();
    private active: boolean = true;
    private closed: boolean = false;
    private scanning: boolean = false;
    private document?: SaveJob;
    private choosing: boolean = false;
    private expiry: number = -1;
    private hostSessions: Map<string, HostSession> = new Map();
    private captureSession?: string;
    private lockTimer: number = -1;
    private unlockedState: boolean = true;
    private pollingState: boolean = false;

    constructor(context: common.UIAbilityContext, controller: webview.WebviewController) {
        this.context = context;
        this.controller = controller;
        this.store = new DeviceStore(context);
        this.lockTimer = setInterval(() => { void this.pollDeviceState(); }, 1000);
        void this.pollDeviceState();
    }

    private trusted(): boolean {
        try { return !this.closed && this.controller.getUrl() === HOME; } catch (_) { return false; }
    }

    private reply(message: Reply): void {
        if (!this.trusted()) return;
        const data = this.codec.encodeToStringSync(this.encoder.encodeInto(JSON.stringify(message)));
        this.controller.runJavaScript("window.foldreachReceive('" + data + "')").catch(() => {});
    }

    private async scan(): Promise<string> {
        if (!this.active || this.scanning || !canScan()) throw new Error('scan');
        this.scanning = true;
        try {
            if (canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
                const options: scanBarcode.ScanOptions = { scanTypes: [scanCore.ScanType.QR_CODE], enableAlbum: true };
                const result = await scanBarcode.startScanForResult(this.context, options);
                const value = result.originalValue;
                if (!value || value.length > 1536 || !value.startsWith('foldreach:1:')) throw new Error('scan');
                return value;
            }
            throw new Error('scan');
        } catch (error) {
            if ((error as BusinessError).code === 1000500002) return '';
            throw new Error('scan');
        } finally { this.scanning = false; }
    }

    private async open(id: string, route: Route): Promise<void> {
        if (this.connections.has(id) || this.connections.size >= 4 || !route ||
            typeof route.kind !== 'string' || typeof route.address !== 'string') throw new Error('invalid');
        const topic = 'wire:' + id;
        const link: Transport = new Transport((bytes: Uint8Array) => {
            if (this.connections.get(id) === link && this.active) {
                this.reply({ topic: topic, value: this.codec.encodeToStringSync(bytes) });
            }
        }, () => {
            if (this.connections.get(id) !== link) return;
            this.connections.delete(id);
            this.reply({ topic: topic, value: null });
        });
        this.connections.set(id, link);
        await link.open(route.kind, route.address.toLowerCase());
    }

    private async canInject(): Promise<boolean> {
        try {
            if (deviceInfo.sdkApiVersion < 26) return false;
            const info = bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
            const token = info.appInfo.accessTokenId;
            return abilityAccessCtrl.createAtManager().checkAccessTokenSync(token, CONTROL_PERMISSION) ===
                abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED;
        }
        catch (_) { return false; }
    }

    /** Reads the platform lock and sleep state. A failure is treated as locked. */
    private async isUnlocked(): Promise<boolean> {
        try {
            return power.isActive() && await power.isScreenOn() && !await screenLock.isScreenLocked();
        } catch (_) { return false; }
    }

    private async pollDeviceState(): Promise<void> {
        if (this.closed || this.pollingState) return;
        this.pollingState = true;
        try {
            const unlocked = await this.isUnlocked();
            const previous = this.unlockedState;
            this.unlockedState = unlocked;
            if (previous && !unlocked) {
                this.stopHostSessions();
                this.connections.forEach((link: Transport) => link.close());
                this.reply({ topic: 'background', value: null });
            } else if (!previous && unlocked && this.active) {
                this.reply({ topic: 'refresh', value: null });
            }
        } finally {
            this.pollingState = false;
        }
    }

    private async localAddresses(): Promise<string[]> {
        try {
            const result: string[] = [];
            const seen: Set<string> = new Set();
            for (const net of connection.getAllNetsSync()) {
                try {
                    const properties = connection.getConnectionPropertiesSync(net);
                    for (const item of properties.linkAddresses) {
                        const address = item.address.address;
                        const privateAddress = /^10(?:\\.\\d{1,3}){3}$/.test(address) ||
                            /^192\\.168(?:\\.\\d{1,3}){2}$/.test(address) ||
                            /^172\\.(?:1[6-9]|2\\d|3[01])(?:\\.\\d{1,3}){2}$/.test(address) ||
                            /^100\\.(?:6[4-9]|[78]\\d|1[01]\\d|12[0-7])(?:\\.\\d{1,3}){2}$/.test(address);
                        if (privateAddress && !seen.has(address)) {
                            seen.add(address);
                            result.push(address);
                        }
                    }
                } catch (_) { /* A network can disappear during enumeration. */ }
            }
            return result;
        } catch (_) { return []; }
    }

    private async availableDisplays(): Promise<Array<display.Display>> {
        const primary = display.getDefaultDisplaySync();
        let screens: Array<display.Display> = [];
        try { screens = await display.getAllDisplays(); } catch (_) { screens = [primary]; }
        const live = screens.filter((screen: display.Display): boolean =>
            screen.alive && screen.width > 0 && screen.height > 0);
        const ordered = live.filter((screen: display.Display): boolean => screen.id === primary.id);
        ordered.push(...live.filter((screen: display.Display): boolean => screen.id !== primary.id));
        return ordered.length ? ordered : [primary];
    }

    private async prepareHost(request: Request): Promise<Value> {
        if (!this.active || !sessionID(request.session) || !this.unlockedState || !await this.isUnlocked()) throw new Error('locked');
        const existing = this.hostSessions.get(request.session);
        if (existing) throw new Error('busy');
        if (!Number.isInteger(request.index) || request.index < 0) throw new Error('invalid');
        const screens = await this.availableDisplays();
        const count = request.displays ? screens.length : 1;
        if (request.index >= count) throw new Error('permission');
        const control = !!request.control;
        if (control && !await this.canInject()) throw new Error('permission');
        // ArkWeb exposes HOME_SCREEN only. Keep the display index stable and
        // reject a secondary physical display before capture rather than
        // silently sharing the primary display under a different label.
        if (request.index !== 0) throw new Error('media');
        const screen = screens[request.index];
        if (!screen.alive || screen.width <= 0 || screen.height <= 0) throw new Error('media');
        const session: HostSession = {
            id: request.session, displayID: screen.id, displayIndex: request.index,
            width: screen.width, height: screen.height, active: false, control: control,
            buttons: new Set<Button>(), keys: new Set<KeyCode>(), inputQueue: Promise.resolve()
        };
        this.hostSessions.set(request.session, session);
        const media: HostMedia = {
            width: screen.width, height: screen.height, count: count, loopback: false,
            scaleFactor: screen.densityDPI > 0 ? screen.densityDPI / 160 : 1
        };
        return media;
    }

    private async captureHost(request: Request): Promise<null> {
        if (!this.active || !this.unlockedState || !await this.isUnlocked()) throw new Error('locked');
        const session = this.hostSessions.get(request.session);
        if (!session) throw new Error('invalid');
        this.captureSession = session.id;
        return null;
    }

    private async activateHost(request: Request): Promise<null> {
        if (!this.active || !this.unlockedState || !await this.isUnlocked()) throw new Error('locked');
        const session = this.hostSessions.get(request.session);
        if (!session) throw new Error('invalid');
        if (session.control) {
            if (deviceInfo.sdkApiVersion < 26) throw new Error('permission');
            if (!await this.canInject()) throw new Error('permission');
            try {
                session.mouse = await inputEventClient.createMouseController();
                session.keyboard = await inputEventClient.createKeyboardController();
            } catch (_) {
                session.mouse = undefined;
                session.keyboard = undefined;
                this.hostSessions.delete(request.session);
                if (this.captureSession === request.session) this.captureSession = undefined;
                throw new Error('input');
            }
        }
        if (this.hostSessions.get(request.session) !== session || !this.active ||
            !this.unlockedState || !await this.isUnlocked()) {
            this.hostSessions.delete(request.session);
            await this.releaseHost(session);
            throw new Error('locked');
        }
        session.active = true;
        return null;
    }

    private async closeHost(request: Request): Promise<null> {
        const session = this.hostSessions.get(request.session);
        if (!session) return null;
        this.hostSessions.delete(request.session);
        if (this.captureSession === request.session) this.captureSession = undefined;
        await this.releaseHost(session);
        return null;
    }

    private async releaseHost(session: HostSession): Promise<void> {
        session.active = false;
        await session.inputQueue.catch(() => {});
        const mouse = session.mouse;
        const keyboard = session.keyboard;
        session.mouse = undefined;
        session.keyboard = undefined;
        if (mouse) {
            for (const button of session.buttons) await mouse.releaseButton(button).catch(() => {});
        }
        if (keyboard) {
            for (const key of session.keys) await keyboard.releaseKey(key).catch(() => {});
        }
        session.buttons.clear();
        session.keys.clear();
    }

    private stopHostSessions(): void {
        const sessions = Array.from(this.hostSessions.values());
        this.hostSessions.clear();
        this.captureSession = undefined;
        for (const session of sessions) void this.releaseHost(session);
    }

    private async performInput(session: HostSession, request: Request): Promise<null> {
        if (!session.active || !this.unlockedState || !session.mouse || !session.keyboard) {
            throw new Error('permission');
        }
        const input = request.input;
        if (!input || typeof input !== 'object') throw new Error('invalid');
        if (input.pointer) {
            const pointer = input.pointer;
            const kind = pointer._0;
            const x = pointer._1, y = pointer._2;
            if (!['move','drag','leftDown','leftUp','rightDown','rightUp'].includes(kind) ||
                !Number.isFinite(x) || !Number.isFinite(y) || x < 0 || x > 1 || y < 0 || y > 1) throw new Error('invalid');
            await session.mouse.moveTo(session.displayID, Math.round(x * (session.width - 1)),
                Math.round(y * (session.height - 1)));
            const button = kind.startsWith('right') ? Button.RIGHT : Button.LEFT;
            if (kind === 'leftDown' || kind === 'rightDown') {
                await session.mouse.pressButton(button);
                session.buttons.add(button);
            } else if (kind === 'leftUp' || kind === 'rightUp') {
                await session.mouse.releaseButton(button);
                session.buttons.delete(button);
            }
            return null;
        }
        if (input.scroll) {
            const amount = Number(input.scroll._0);
            if (!Number.isInteger(amount) || Math.abs(amount) > 1000) throw new Error('invalid');
            await session.mouse.beginAxis(Axis.SCROLL_VERTICAL, amount);
            await session.mouse.updateAxis(Axis.SCROLL_VERTICAL, amount);
            await session.mouse.endAxis(Axis.SCROLL_VERTICAL);
            return null;
        }
        if (input.key) {
            const value = Number(input.key._0);
            const down = input.key._1 === true;
            const key = keyCode(value);
            if (key === undefined) throw new Error('invalid');
            if (down) {
                await session.keyboard.pressKey(key);
                session.keys.add(key);
            } else {
                await session.keyboard.releaseKey(key);
                session.keys.delete(key);
            }
            return null;
        }
        if (input.text) {
            const text = input.text._0;
            if (typeof text !== 'string' || text.length > 512) throw new Error('invalid');
            const shift = KeyCode.KEYCODE_SHIFT_LEFT;
            for (const value of Array.from(text)) {
                const item = textKey(value);
                if (!item) continue;
                const ownShift = item.shift && !session.keys.has(shift);
                const ownKey = !session.keys.has(item.key);
                if (ownShift) await session.keyboard.pressKey(shift);
                if (ownKey) {
                    await session.keyboard.pressKey(item.key);
                    await session.keyboard.releaseKey(item.key);
                }
                if (ownShift) await session.keyboard.releaseKey(shift);
            }
            return null;
        }
        throw new Error('invalid');
    }

    private async inputHost(request: Request): Promise<null> {
        if (!this.active || !this.unlockedState || !await this.isUnlocked()) throw new Error('locked');
        const session = this.hostSessions.get(request.session);
        if (!session || !session.active || !session.control || !session.mouse || !session.keyboard) {
            throw new Error('permission');
        }
        const operation = session.inputQueue.then(() => this.performInput(session, request));
        session.inputQueue = operation.then(() => {}, () => {});
        return operation;
    }

    /** Grants a WebView screen capture request only after a live host session asked for it. */
    allowScreenCapture(): boolean {
        if (!this.unlockedState || !this.active || !this.captureSession || !this.hostSessions.has(this.captureSession)) return false;
        this.captureSession = undefined;
        return true;
    }

    private clearDocument(): void {
        clearTimeout(this.expiry);
        this.expiry = -1;
        this.document?.clear();
        this.document = undefined;
        this.choosing = false;
    }

    private async save(request: Request): Promise<boolean> {
        if (request.op === 'saveCancel') {
            if (this.document?.id === request.fileID) this.clearDocument();
            return true;
        }
        if (!this.active || this.closed) throw new Error('closed');
        if (request.op === 'saveStart') {
            if (this.document || typeof request.name !== 'string' || this.encoder.encodeInto(request.name).length > 160) {
                throw new Error('invalid');
            }
            this.document = new SaveJob(request.fileID, request.name, request.size);
            this.expiry = setTimeout(() => this.clearDocument(), 175000);
            return true;
        }
        const job = this.document;
        if (!job || this.choosing || job.id !== request.fileID) throw new Error('invalid');
        if (request.op === 'saveChunk') {
            if (typeof request.data !== 'string' || request.data.length > 262144) throw new Error('invalid');
            const bytes = this.codec.decodeSync(request.data);
            try {
                if (this.codec.encodeToStringSync(bytes) !== request.data) throw new Error('invalid');
                job.append(request.fileID, request.offset, bytes);
            } finally { bytes.fill(0); }
            return true;
        }
        if (request.op !== 'saveFinish') throw new Error('invalid');
        const complete = job.seal(request.fileID);
        this.choosing = true;
        try {
            const destination = new picker.DocumentViewPicker(this.context);
            const options = new picker.DocumentSaveOptions();
            options.newFileNames = [job.name];
            const selected = await destination.save(options);
            if (this.document !== job || !this.trusted() || selected.length !== 1) return false;
            const file = await fileIo.open(selected[0], fileIo.OpenMode.WRITE_ONLY);
            try {
                const info = await fileIo.stat(file.fd);
                if (info.size !== 0 || this.document !== job || !this.trusted()) throw new Error('invalid');
                try {
                    const n = await fileIo.write(file.fd, complete.buffer);
                    if (n !== complete.length || this.document !== job) throw new Error('storage');
                    await fileIo.fsync(file.fd);
                } catch (_) {
                    await fileIo.truncate(file.fd, 0);
                    throw new Error('storage');
                }
            } finally { await fileIo.close(file); }
            return true;
        } catch (_) {
            throw new Error('storage');
        } finally { if (this.document === job) this.clearDocument(); }
    }

    private async handle(request: Request): Promise<Value> {
        if (request.op === 'info') {
            const unlocked = await this.isUnlocked();
            this.unlockedState = unlocked;
            const info: Info = { platform: 'harmonyos', host: true, unlocked: unlocked, canControl: unlocked && await this.canInject(),
                addresses: await this.localAddresses(), camera: canScan() };
            return info;
        }
        if (request.op === 'readBook') return this.store.read();
        if (request.op === 'writeBook') {
            await this.store.write(request.book, request.previous);
            return null;
        }
        if (request.op === 'scan') return this.scan();
        if (request.op === 'saveStart' || request.op === 'saveChunk' || request.op === 'saveFinish' ||
            request.op === 'saveCancel') return this.save(request);
        if (request.op === 'prepare') return this.prepareHost(request);
        if (request.op === 'capture') return this.captureHost(request);
        if (request.op === 'activate') return this.activateHost(request);
        if (request.op === 'input') return this.inputHost(request);
        if (request.op === 'stop') return this.closeHost(request);
        const id = request.socket;
        if (typeof id !== 'string' || !/^[0-9a-f]{32}$/.test(id)) throw new Error('invalid');
        if (request.op === 'close') {
            this.connections.get(id)?.close();
            return null;
        }
        if (!this.active) throw new Error('closed');
        if (request.op === 'open') {
            await this.open(id, request.route);
            return null;
        }
        const link = this.connections.get(id);
        if (request.op === 'write' && link && typeof request.data === 'string' && request.data.length <= 349528) {
            await link.send(this.codec.decodeSync(request.data));
            return null;
        }
        throw new Error('invalid');
    }

    postMessage(payload: string): void {
        if (typeof payload !== 'string' || payload.length > 2100000 || this.closed) return;
        // Return from the synchronous ArkWeb proxy before calling back into the web controller.
        Promise.resolve().then(() => this.dispatch(payload)).catch(() => {});
    }

    private async dispatch(payload: string): Promise<void> {
        if (!this.trusted()) return;
        const request = JSON.parse(payload) as Request;
        if (typeof request.id !== 'string' || !/^[0-9a-f]{32}$/.test(request.id)) return;
        try {
            const value = await this.handle(request);
            this.reply({ id: request.id, ok: true, value: value });
        } catch (_) {
            const storage = request.op === 'writeBook' || request.op === 'readBook';
            this.reply({ id: request.id, ok: false, reason: storage ? 'storage' : 'unavailable' });
        }
    }

    foreground(active: boolean): void {
        this.active = active;
        if (active) return;
        this.stopHostSessions();
        if (!this.choosing || this.closed) this.clearDocument();
        this.reply({ topic: 'background', value: null });
        this.connections.forEach((link: Transport) => link.close());
    }

    destroy(): void {
        this.closed = true;
        if (this.lockTimer >= 0) {
            clearInterval(this.lockTimer);
            this.lockTimer = -1;
        }
        this.foreground(false);
        this.store.close();
    }
}
