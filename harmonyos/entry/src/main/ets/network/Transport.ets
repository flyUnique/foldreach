import { socket, connection } from '@kit.NetworkKit';
import { cert } from '@kit.DeviceCertificateKit';
import { checkDNS, Frames, validTarget } from './Policy';

/** A single bounded signaling connection. Never send a join until TLS and DNS identity both pass. */
export class Transport {
    private tcp?: socket.TCPSocket;
    private tls?: socket.TLSSocket;
    private connecting: boolean = false;
    private closed: boolean = false;
    private ready: boolean = false;
    private frames: Frames;
    private ended: () => void;

    constructor(receive: (data: Uint8Array) => void, ended: () => void) {
        this.frames = new Frames(receive);
        this.ended = ended;
    }

    private check(): void {
        if (this.closed) throw new Error('closed');
    }

    private receive(data: ArrayBuffer): void {
        if (this.closed) return;
        if (!this.ready) return this.close();
        try { this.frames.feed(data); } catch (_) { this.close(); }
    }

    private ipv4(value: string): number | undefined {
        const pieces = value.split('.');
        if (pieces.length !== 4 || !pieces.every((part: string): boolean =>
            /^(0|[1-9][0-9]{0,2})$/.test(part) && Number(part) <= 255)) return undefined;
        return Number(pieces[0]) * 16777216 + Number(pieces[1]) * 65536 +
            Number(pieces[2]) * 256 + Number(pieces[3]);
    }

    private sameSubnet(left: number, right: number, prefix: number): boolean {
        if (!Number.isInteger(prefix) || prefix < 0 || prefix > 32) return false;
        if (prefix === 0) return true;
        const block = Math.pow(2, 32 - prefix);
        return Math.floor(left / block) === Math.floor(right / block);
    }

    /** Selects the interface whose route contains a private LAN target. */
    private lanNetwork(target: string): connection.NetHandle | undefined {
        const wanted = this.ipv4(target);
        if (wanted === undefined) return undefined;
        let fallback: connection.NetHandle | undefined;
        try {
            const defaultNet = connection.getDefaultNetSync();
            fallback = defaultNet;
            const defaultProperties = connection.getConnectionPropertiesSync(defaultNet);
            for (const item of defaultProperties.linkAddresses) {
                const address = this.ipv4(item.address.address);
                if (address !== undefined && this.sameSubnet(address, wanted, item.prefixLength)) return defaultNet;
            }
            for (const net of connection.getAllNetsSync()) {
                try {
                    const properties = connection.getConnectionPropertiesSync(net);
                    for (const item of properties.linkAddresses) {
                        const address = this.ipv4(item.address.address);
                        if (address !== undefined && this.sameSubnet(address, wanted, item.prefixLength)) return net;
                    }
                } catch (_) { /* The interface may disappear during roaming. */ }
            }
        } catch (_) { /* Binding is best effort; connect will report unavailable. */ }
        return fallback;
    }

    private async bindSocket(tcp: socket.TCPSocket | socket.TLSSocket,
        network: connection.NetHandle | undefined, address: string, family: number,
        allowFallback: boolean = false): Promise<void> {
        if (network) {
            try { await network.bindSocket(tcp as socket.TCPSocket); }
            catch (_) {
                // NetHandle documents TCPSocket/UDPSocket. Some HarmonyOS
                // releases accept a TLSSocket as well, while older releases
                // reject the cast. Keep mesh connectivity on the default
                // route when that platform limitation is encountered.
                if (!allowFallback) throw new Error('network');
            }
        }
        await tcp.bind({ address: address, family: family, port: 0 });
    }

    private async connectLAN(target: string): Promise<void> {
        try {
            const tcp = socket.constructTCPSocketInstance();
            this.tcp = tcp;
            await this.bindSocket(tcp, this.lanNetwork(target), '0.0.0.0', 1);
            this.check();
            tcp.on('message', (message: socket.SocketMessageInfo) => this.receive(message.message));
            tcp.on('close', () => this.close());
            tcp.on('error', () => this.close());
            await tcp.connect({ address: { address: target, family: 1, port: 46172 }, timeout: 8000 });
        } catch (_) {
            throw new Error('unavailable');
        }
    }

    private async connectMesh(host: string): Promise<void> {
        try {
            const network = connection.getDefaultNetSync();
            const addresses = await network.getAddressesByName(host);
            this.check();
            const remote = addresses.find((a: connection.NetAddress) => a.family === 1) ?? addresses[0];
            if (!remote) throw new Error('unavailable');
            const family = remote.address.includes(':') ? 2 : 1;
            const tls = socket.constructTLSSocketInstance();
            this.tls = tls;
            await this.bindSocket(tls, network, family === 2 ? '::' : '0.0.0.0', family, true);
            this.check();
            await tls.setExtraOptions({ socketTimeout: 8 });
            this.check();
            tls.on('message', (message: socket.SocketMessageInfo) => this.receive(message.message));
            tls.on('close', () => this.close());
            tls.on('error', () => this.close());
            const secureOptions: socket.TLSSecureOptions = { protocols: [socket.Protocol.TLSv13] };
            await tls.connect({
                address: { address: remote.address, family: family, port: 46173 },
                secureOptions: secureOptions, skipRemoteValidation: false
            });
            this.check();
            const leaf = await tls.getRemoteCertificate();
            if (!leaf || leaf.encodingFormat !== cert.EncodingFormat.FORMAT_DER || !checkDNS(leaf.data, host)) {
                throw new Error('unavailable');
            }
            await tls.setExtraOptions({ socketTimeout: 0 });
        } catch (_) {
            throw new Error('unavailable');
        }
    }

    async open(kind: string, target: string): Promise<void> {
        this.check();
        this.connecting = true;
        try {
            if (!validTarget(kind, target)) throw new Error('invalid');
            if (kind === 'lan') await this.connectLAN(target);
            else await this.connectMesh(target);
            this.check();
            this.ready = true;
        } finally {
            this.connecting = false;
            if (this.closed) this.release();
            else if (!this.ready) this.close();
        }
    }

    async send(data: Uint8Array): Promise<void> {
        try {
            this.check();
            if (!this.ready || !data.length || data.length > 262144) throw new Error('invalid');
            const frame = new Uint8Array(data.length + 4);
            new DataView(frame.buffer).setUint32(0, data.length, false);
            frame.set(data, 4);
            if (this.tls) await this.tls.send(frame.buffer);
            else if (this.tcp) await this.tcp.send({ data: frame.buffer });
            else throw new Error('closed');
        } catch (_) {
            this.close();
            throw new Error('closed');
        }
    }

    close(): void {
        if (this.closed) return;
        this.closed = true;
        this.ended();
        if (!this.connecting) this.release();
    }

    private release(): void {
        const tcp = this.tcp;
        const tls = this.tls;
        this.tcp = undefined;
        this.tls = undefined;
        try {
            if (tcp) { tcp.off('message'); tcp.off('close'); tcp.off('error'); }
            if (tls) { tls.off('message'); tls.off('close'); tls.off('error'); }
        } catch (_) {
            // A failed bind may not have event listeners.
        } finally {
            try {
                tcp?.close().catch(() => {});
                tls?.close().catch(() => {});
            } catch (_) { /* Already closed. */ }
        }
    }
}
