// Keep pairing codes, URLs with parameters, userinfo, IP literals and non-HTTPS schemes out of the launcher.
function normalize(raw) {
    if (typeof raw !== 'string' || raw.length > 264) return '';
    const value = raw.trim().toLowerCase();
    const name = value.replace(/^https:\/\//, '').replace(/\/$/, '');
    const parts = name.split('.');
    if (name.length > 253 || parts.length < 2 || !/^[a-z]{2,63}$/.test(parts[parts.length - 1])) return '';
    if (!parts.every(part => /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(part))) return '';
    return 'https://' + name;
}

function accepts(origin, allowed) {
    return !!origin && normalize(origin) === origin && (allowed.length === 0 || allowed.includes(origin));
}

module.exports = {normalize, accepts};
