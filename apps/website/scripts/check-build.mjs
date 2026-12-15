import assert from 'node:assert/strict';
import { readFile, readdir } from 'node:fs/promises';

const site = new URL('../', import.meta.url);
const output = new URL('dist/', site);
const catalog = JSON.parse(await readFile(new URL('../../../catalog/catalog.json', import.meta.url), 'utf8'));
assert.deepEqual(JSON.parse(await readFile(new URL('catalog.json', output), 'utf8')), catalog);
for (const route of ['index.html', 'features/index.html', 'skills/index.html', 'library/index.html', 'invite/index.html', 'billing/index.html', 'app/index.html', 'download/index.html', 'privacy/index.html', 'terms/index.html', 'support/index.html', 'account-deletion/index.html', 'sms/index.html', 'contribute/index.html', '404.html']) {
  const html = await readFile(new URL(route, output), 'utf8');
  assert.match(html, /<h1[ >]/, `${route} must be prerendered`);
  assert.doesNotMatch(html, /https:\/\/app\.heytim\.com/, `${route} must not link to retired browser chat`);
  const path = route === 'index.html' ? '/' : route === '404.html' ? '/404/' : `/${route.replace('index.html', '')}`;
  assert(html.includes(`<link rel="canonical" href="https://heytim.ai${path}"`), `${route} needs its own canonical URL`);
  const title = html.match(/<title>([^<]*)<\/title>/)?.[1];
  assert(html.includes(`<meta property="og:title" content="${title}"`), `${route} needs matching share metadata`);
}
const sitemap = await readFile(new URL('sitemap.xml', output), 'utf8');
const sitemapURLs = [...sitemap.matchAll(/<loc>([^<]+)<\/loc>/g)].map(([, location]) => new URL(location));
assert(sitemapURLs.length > 0, 'The sitemap must contain public pages');
for (const url of sitemapURLs) {
  assert.equal(url.origin, 'https://heytim.ai');
  assert.equal(url.search, '');
  assert.equal(url.hash, '');
}
const sitemapPaths = new Set(sitemapURLs.map((url) => url.pathname));
assert(sitemapPaths.has('/features/'));
assert(sitemapPaths.has('/support/'));
assert(sitemapPaths.has('/account-deletion/'));
const privacyPage = await readFile(new URL('privacy/index.html', output), 'utf8');
assert.match(privacyPage, /Apple Push Notification service \(APNs\)/);
assert.match(privacyPage, /Apple Health access/);
assert.match(privacyPage, /Turn Off AI Processing/);
assert.match(await readFile(new URL('account-deletion/index.html', output), 'utf8'), /Settings/);
for (const route of ['/invite/', '/app/', '/billing/', '/404/']) assert(!sitemapPaths.has(route));
for (const route of ['invite', 'app', 'billing']) {
  assert.match(await readFile(new URL(`${route}/index.html`, output), 'utf8'), /name="robots" content="noindex, follow"/);
}
for (const skill of catalog.skills) {
  assert.equal(await readFile(new URL(skill.path, output), 'utf8'),
    await readFile(new URL(`../../../catalog/${skill.path}`, import.meta.url), 'utf8'));
}
const associationSource = await readFile(new URL('.well-known/apple-app-site-association', output), 'utf8');
const association = JSON.parse(associationSource);
assert.equal(await readFile(new URL('apple-app-site-association', output), 'utf8'), associationSource);
assert(association.applinks.details[0].appIDs.includes('GVXC5FQ2RP.com.heytim.app'));
const project = await readFile(new URL('../../iOS/HeyTimApple.xcodeproj/project.pbxproj', import.meta.url), 'utf8');
const bundleID = project.match(/PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);/)?.[1];
assert.ok(bundleID, 'Missing Apple app bundle ID');
const team = association.applinks.details[0].appIDs[0].split('.')[0];
assert.deepEqual(association.webcredentials.apps, [`${team}.${bundleID}`]);
assert(association.applinks.details[0].components.some((component) => component['/'] === '/billing*'));
assert(association.applinks.details[0].components.some((component) => component['/'] === '/plaid-oauth*'));
const assets = await readdir(new URL('assets/', output));
let javascriptBytes = 0;
for (const file of assets.filter((name) => name.endsWith('.js'))) {
  const bytes = await readFile(new URL(`assets/${file}`, output));
  javascriptBytes += bytes.length;
  assert.doesNotMatch(bytes.toString(), /expo-router|USER_AUTH|user_pool_id|demo-thumbnail-preview|aws-amplify/);
}
assert(javascriptBytes < 400_000, `Marketing site JS exceeded 400 KB: ${javascriptBytes}`);
console.log(`Public website checks passed: ${catalog.skills.length} skills, ${javascriptBytes} JS bytes, no chat/auth/Expo bundle.`);
