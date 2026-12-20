import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';

export default class EntryAbility extends UIAbility {
    onWindowStageCreate(stage: window.WindowStage): void {
        AppStorage.setOrCreate('foldreachActive', true);
        try {
            stage.loadContent('pages/Index').catch(() => this.context.terminateSelf().catch(() => {}));
        } catch (_) {
            this.context.terminateSelf().catch(() => {});
        }
    }

    onForeground(): void { AppStorage.setOrCreate('foldreachActive', true); }
    onBackground(): void { AppStorage.setOrCreate('foldreachActive', false); }
    onWindowStageDestroy(): void { AppStorage.setOrCreate('foldreachActive', false); }
}
