const {normalize, accepts} = require('../../origin');
const sites = require('../../sites');
const preference = 'foldreach.gateway.v1';

Page({
    data: {input:'', saved:'', error:'', opening:false},
    onLoad() {
        wx.hideShareMenu();
        let saved = '';
        try {
            const last = wx.getStorageSync(preference);
            if (accepts(last, sites)) saved = last;
        } catch (_) { /* A trusted gateway can still be selected this time. */ }
        const initial = sites.length === 1 && accepts(sites[0],sites) ? sites[0] : '';
        this.setData({saved, input:saved || initial});
    },
    onShow() {
        this.setData({opening:false});
        getApp().nextOrigin = '';
    },
    onUnload() { this.disposed = true; },
    edit(event) {
        this.setData({input:event.detail.value, error:''});
    },
    scan() {
        wx.scanCode({
            scanType:['qrCode'],
            success: result => {
                if (this.disposed) return;
                const origin = normalize(result.result);
                if (!accepts(origin,sites)) {
                    this.setData({error:'请扫网关地址码。设备配对码请在控制台里使用。'});
                    return;
                }
                this.setData({input:origin, error:''});
            },
            fail: result => {
                if (!this.disposed && !/cancel/i.test(result.errMsg || '')) {
                    this.setData({error:'无法识别网关地址，请手动输入。'});
                }
            }
        });
    },
    forget() {
        try {
            wx.removeStorageSync(preference);
            this.setData({saved:'', input:'', error:''});
        } catch (_) { this.setData({error:'无法清除记录，请检查小程序存储空间。'}); }
    },
    open() {
        if (this.data.opening) return;
        const origin = normalize(this.data.input);
        if (!accepts(origin,sites)) {
            this.setData({error:origin ? '此网关不在允许的站点中。' : '请输入 HTTPS 业务域名，去掉端口和路径。'});
            return;
        }
        this.setData({opening:true, error:''});
        const enter = () => {
            if (this.disposed) return;
            getApp().nextOrigin = origin;
            wx.navigateTo({
                url:'/pages/controller/index',
                fail:() => {
                    getApp().nextOrigin = '';
                    this.setData({opening:false, error:'无法打开控制台，请返回重试。'});
                }
            });
        };
        if (this.data.saved === origin) {
            enter();
            return;
        }
        wx.showModal({
            title:'信任并记住此网关？',
            content:origin + '\n该站点提供控制台程序，能访问此站的设备身份和远程画面。请先核对域名和运营者。',
            confirmText:'信任打开',
            cancelText:'取消',
            success: result => {
                if (this.disposed) return;
                if (!result.confirm) { this.setData({opening:false}); return; }
                try {
                    wx.setStorageSync(preference,origin);
                    this.setData({input:origin, saved:origin});
                } catch (_) { this.setData({error:'网关地址未能保存，下次请重新确认。'}); }
                enter();
            },
            fail: () => this.setData({opening:false, error:'请重新确认网关地址。'})
        });
    }
});
