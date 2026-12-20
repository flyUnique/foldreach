import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';

interface SavedPeer { grant?: Object }
interface RecoveryBook { peers: SavedPeer[]; paused: boolean }

function isFirstRecovery(old: string, next: string, previous: number): boolean {
    if (previous !== 1) return false;
    const before = JSON.parse(old) as RecoveryBook;
    const after = JSON.parse(next) as RecoveryBook;
    return before.peers.length === 0 && after.paused === true &&
        after.peers.every((peer: SavedPeer) => peer.grant === undefined);
}

interface Header {
    version: number;
    revision: number;
    seed: string;
}

function validate(text: string, rev: number): Header {
    if (!text || text.length > 1048576) throw new Error('storage');
    const header = JSON.parse(text) as Header;
    if ((header.version !== 1 && header.version !== 2) || header.revision !== rev || !Number.isSafeInteger(rev) || rev < 1 ||
        typeof header.seed !== 'string' || !/^[A-Za-z0-9+/]{43}=$/.test(header.seed)) throw new Error('storage');
    return header;
}

/** Private encrypted RDB. Conditional writes preserve newer identities and unrecognized formats. */
export class DeviceStore {
    private pending?: Promise<relationalStore.RdbStore>;
    private context: common.UIAbilityContext;
    private closed: boolean = false;

    constructor(context: common.UIAbilityContext) { this.context = context; }

    private async create(): Promise<relationalStore.RdbStore> {
        let store: relationalStore.RdbStore | undefined;
        try {
            store = await relationalStore.getRdbStore(this.context, {
                name: 'devices.db', encrypt: true, securityLevel: relationalStore.SecurityLevel.S3, allowRebuild: false
            });
            await store.executeSql('CREATE TABLE IF NOT EXISTS books (id INTEGER PRIMARY KEY, rev INTEGER NOT NULL, body TEXT NOT NULL)');
            return store;
        } catch (_) {
            if (store) this.release(store);
            throw new Error('storage');
        }
    }

    private async open(): Promise<relationalStore.RdbStore> {
        if (this.closed) throw new Error('storage');
        if (!this.pending) this.pending = this.create();
        const store = await this.pending;
        if (this.closed) throw new Error('storage');
        return store;
    }

    async read(): Promise<string | null> {
        try {
            const store = await this.open();
            const rows = await store.querySql('SELECT rev, body FROM books WHERE id = 1');
            try {
                if (rows.rowCount === 0) return null;
                if (!rows.goToFirstRow()) throw new Error('storage');
                const body = rows.getString(1);
                validate(body, rows.getLong(0));
                return body;
            } finally {
                rows.close();
            }
        } catch (_) {
            throw new Error('storage');
        }
    }

    async write(body: string, previous: number): Promise<void> {
        try {
            const rev = previous + 1;
            const header = validate(body, rev);
            const store = await this.open();
            if (previous === 0) {
                if (await store.insert('books', { id: 1, rev: rev, body: body }) !== 1) throw new Error('storage');
                return;
            }
            const prior = await this.read();
            if (prior === null || this.closed ||
                (validate(prior, previous).seed !== header.seed && !isFirstRecovery(prior, body, previous))) throw new Error('storage');
            const condition = new relationalStore.RdbPredicates('books').equalTo('id', 1).equalTo('rev', previous);
            if (await store.update({ rev: rev, body: body }, condition) !== 1) throw new Error('storage');
        } catch (_) {
            throw new Error('storage');
        }
    }

    private release(store: relationalStore.RdbStore): void {
        try { store.close().catch(() => {}); } catch (_) { /* Already closed. */ }
    }

    close(): void {
        this.closed = true;
        this.pending?.then((store: relationalStore.RdbStore) => this.release(store)).catch(() => {});
    }
}
