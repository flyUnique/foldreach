const {accepts} = require('../../origin');
const sites = require('../../sites');

Page({
    data:{url:'', hidden:false, canRetry:false, error:''},
    onLoad() {
        wx.hideShareMenu();
        const app = getApp();
        const origin = app.nextOrigin;
        app.nextOrigin = '';
        if (!accepts(origin,sites)) {
            this.setData({error:'请返回工作台，先确认要使用的网关。'});
            return;
        }
        this.origin = origin;
        this.reopen();
    },
    onShow() { if (this.data.hidden) this.setData({hidden:false}); },
    onHide() {
        // Removing the WebView releases the peer connection even if the embedded page is suspended.
        this.setData({url:'', hidden:true});
    },
    onUnload() { this.origin = ''; },
    reopen() {
        if (this.data.hidden || !accepts(this.origin,sites)) return;
        this.setData({error:'', canRetry:true, url:this.origin + '/?client=wechat'});
    },
    failed() {
        if (!this.data.url) return;
        this.setData({url:'', error:'加载失败，请确认网络、HTTPS 证书和微信业务域名配置。'});
    },
    back() { wx.navigateBack(); }
});
