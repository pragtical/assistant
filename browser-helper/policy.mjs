import dns from 'node:dns/promises';
import ipaddr from 'ipaddr.js';

export function publicAddress(address) {
  try { return ipaddr.process(address).range() === 'unicast'; }
  catch { return false; }
}

export function searchUrl(template, query) {
  if (typeof template !== 'string' || template.split('{query}').length !== 2) {
    throw new Error('Custom search URL must contain exactly one {query} placeholder.');
  }
  const url = new URL(template.replace('{query}', encodeURIComponent(query)));
  if (url.protocol !== 'https:' || url.username || url.password || url.hash) {
    throw new Error('Search URLs must use HTTPS without credentials or fragments.');
  }
  return url.href;
}

export async function resolveDestination(value, { lookup = dns.lookup, fixtureOrigin } = {}) {
  const url = new URL(value);
  if (fixtureOrigin && url.origin === fixtureOrigin) return { url, addresses: [{ address: url.hostname }] };
  if (url.protocol !== 'https:' || url.username || url.password) {
    throw new Error('Only public HTTPS destinations are permitted.');
  }
  const host = url.hostname.replace(/^\[|\]$/g, '');
  if (host === 'localhost' || host.endsWith('.localhost') || host.endsWith('.local')) {
    throw new Error('Local destinations are not permitted.');
  }
  const addresses = ipaddr.isValid(host) ? [{ address: host }] : await lookup(host, { all: true });
  if (!addresses.length || addresses.some(item => !publicAddress(item.address))) {
    throw new Error('Private, reserved, and link-local destinations are not permitted.');
  }
  return { url, addresses };
}

export async function validateDestination(value, options) {
  return (await resolveDestination(value, options)).url;
}

export function resultUrl(href, engine, base) {
  try {
    let url = new URL(href, base);
    if (engine === 'google' && url.pathname === '/url') {
      url = new URL(url.searchParams.get('q') || url.searchParams.get('url'));
    } else if (engine === 'duckduckgo' && url.searchParams.has('uddg')) {
      url = new URL(url.searchParams.get('uddg'));
    } else if (engine === 'bing' && url.pathname.startsWith('/ck/')) {
      const target = url.searchParams.get('u');
      if (target?.startsWith('a1')) url = new URL(Buffer.from(target.slice(2), 'base64url').toString());
    }
    if (!['http:', 'https:'].includes(url.protocol) || url.username || url.password) return null;
    const host = url.hostname.replace(/^\[|\]$/g, '');
    if (host === 'localhost' || host.endsWith('.local') || host.endsWith('.localhost')
      || (ipaddr.isValid(host) && !publicAddress(host))) return null;
    url.hash = '';
    return url.href;
  } catch { return null; }
}
