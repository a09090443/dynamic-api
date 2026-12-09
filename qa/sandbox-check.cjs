'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

// --- SOAP structural assertions (pure functions, exported for offline counterexamples) ---
const SOAP11_NS = 'http://schemas.xmlsoap.org/soap/envelope/';
const XML_NS = 'http://www.w3.org/XML/1998/namespace';
const ENTITIES = { lt: '<', gt: '>', amp: '&', quot: '"', apos: "'" };
const decodeXml = s => s.replace(/&(#x[0-9a-fA-F]+|#[0-9]+|[a-z]+);/g, (raw, e) => {
  if (e[0] === '#') return String.fromCodePoint(e[1] === 'x' ? parseInt(e.slice(2), 16) : parseInt(e.slice(1), 10));
  if (!(e in ENTITIES)) throw new Error(`XML: unknown entity ${raw}`);
  return ENTITIES[e];
});
// Minimal namespace-aware XML parser: elements, attributes, text, CDATA, comments and PIs.
// DOCTYPE is rejected. Each element: { ns, local, prefix, attrs, children }; text: { text }.
function parseXml(xml) {
  const doc = { children: [] };
  const stack = [{ node: doc, scope: { xml: XML_NS } }];
  const tagRe = /<([^\s/>]+)((?:\s+[^\s=/>]+\s*=\s*(?:"[^"]*"|'[^']*'))*)\s*(\/?)>/y;
  const attrRe = /([^\s=/>]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/g;
  const split = qname => { const at = qname.indexOf(':'); return at < 0 ? ['', qname] : [qname.slice(0, at), qname.slice(at + 1)]; };
  let i = 0;
  const until = (token, from) => { const end = xml.indexOf(token, from); if (end < 0) throw new Error(`XML: unterminated ${token} at ${from}`); return end; };
  while (i < xml.length) {
    const top = stack[stack.length - 1];
    if (xml.startsWith('<?', i)) { i = until('?>', i) + 2; continue; }
    if (xml.startsWith('<!--', i)) { i = until('-->', i) + 3; continue; }
    if (xml.startsWith('<![CDATA[', i)) { const end = until(']]>', i); top.node.children.push({ text: xml.slice(i + 9, end) }); i = end + 3; continue; }
    if (xml.startsWith('<!', i)) throw new Error('XML: DOCTYPE/declarations are not allowed');
    if (xml.startsWith('</', i)) {
      const end = until('>', i);
      const name = xml.slice(i + 2, end).trim();
      if (stack.length === 1 || top.node.qname !== name) throw new Error(`XML: mismatched end tag </${name}>`);
      stack.pop();
      i = end + 1;
      continue;
    }
    if (xml[i] === '<') {
      tagRe.lastIndex = i;
      const m = tagRe.exec(xml);
      if (!m) throw new Error(`XML: malformed tag at ${i}`);
      const scope = { ...top.scope };
      const rawAttrs = [];
      for (const a of m[2].matchAll(attrRe)) {
        const value = decodeXml(a[2] ?? a[3]);
        if (a[1] === 'xmlns') scope[''] = value;
        else if (a[1].startsWith('xmlns:')) scope[a[1].slice(6)] = value;
        else rawAttrs.push([a[1], value]);
      }
      const [prefix, local] = split(m[1]);
      if (prefix && !(prefix in scope)) throw new Error(`XML: undeclared prefix ${prefix}`);
      const node = { qname: m[1], prefix, local, ns: scope[prefix] || null, scope, attrs: rawAttrs, children: [] };
      top.node.children.push(node);
      if (!m[3]) stack.push({ node, scope });
      i = tagRe.lastIndex;
      continue;
    }
    const next = xml.indexOf('<', i);
    const end = next < 0 ? xml.length : next;
    top.node.children.push({ text: decodeXml(xml.slice(i, end)) });
    i = end;
  }
  if (stack.length !== 1) throw new Error(`XML: unclosed element <${stack[stack.length - 1].node.qname}>`);
  const roots = elementsOf(doc);
  if (roots.length !== 1) throw new Error(`XML: expected one root element, got ${roots.length}`);
  return roots[0];
}
const elementsOf = node => node.children.filter(c => 'local' in c);
const textOf = node => node.children.filter(c => 'text' in c).map(c => c.text).join('');
const qn = el => `{${el.ns ?? ''}}${el.local}`;
// Compare namespace + local name recursively; child element list must match exactly
// (missing, extra or reordered fields fail) and leaf text must be identical.
function assertSameElement(actual, expected, where) {
  assert.equal(qn(actual), qn(expected), `${where}: element name/namespace`);
  const actualKids = elementsOf(actual);
  const expectedKids = elementsOf(expected);
  assert.deepEqual(actualKids.map(qn), expectedKids.map(qn), `${where}: child elements of ${qn(expected)}`);
  if (expectedKids.length === 0) {
    assert.equal(textOf(actual), textOf(expected), `${where}/${expected.local}: value`);
    return;
  }
  assert.equal(textOf(actual).trim(), '', `${where}/${expected.local}: unexpected mixed text`);
  expectedKids.forEach((kid, n) => assertSameElement(actualKids[n], kid, `${where}/${expected.local}`));
}
function soapBodyElements(responseText, label) {
  const envelope = parseXml(responseText);
  assert.equal(qn(envelope), `{${SOAP11_NS}}Envelope`, `${label}: root must be SOAP 1.1 Envelope`);
  const bodies = elementsOf(envelope).filter(el => qn(el) === `{${SOAP11_NS}}Body`);
  assert.equal(bodies.length, 1, `${label}: Envelope must contain exactly one Body`);
  return elementsOf(bodies[0]);
}
// Success: Body holds exactly one element that structurally equals the expected Mock XML.
function assertSoapSuccess(responseText, expectedXml, label) {
  const kids = soapBodyElements(responseText, label);
  assert.equal(kids.length, 1, `${label}: Body must contain exactly one response element`);
  assertSameElement(kids[0], parseXml(expectedXml), label);
}
// Fault: Body/Fault (SOAP 1.1); faultcode QName local part === 'Server'; faultstring exact.
function assertSoapFault(responseText, expectedFaultString, label) {
  const kids = soapBodyElements(responseText, label);
  assert.equal(kids.length, 1, `${label}: Body must contain exactly one element`);
  assert.equal(qn(kids[0]), `{${SOAP11_NS}}Fault`, `${label}: Body element must be SOAP Fault`);
  const pick = name => {
    const found = elementsOf(kids[0]).filter(el => el.local === name);
    assert.equal(found.length, 1, `${label}: Fault must contain exactly one ${name}`);
    return found[0];
  };
  const faultcode = textOf(pick('faultcode')).trim();
  assert.equal(faultcode.slice(faultcode.lastIndexOf(':') + 1), 'Server', `${label}: faultcode local part (got ${faultcode})`);
  assert.equal(textOf(pick('faultstring')), expectedFaultString, `${label}: faultstring`);
}
module.exports = { parseXml, assertSoapSuccess, assertSoapFault };
if (require.main !== module) return;

const { chromium, expect } = require(process.env.AI_TEAM_E2E_PLAYWRIGHT);
const base = process.env.AI_TEAM_E2E_BASE;
const mode = process.env.AI_TEAM_E2E_MODE;
const output = process.env.AI_TEAM_E2E_OUTPUT;
const modeResults = path.resolve('nextjs-dynamic-api-manager', 'test-results', `sandbox-${mode}`);
const cases = [];
fs.mkdirSync(output, { recursive: true });
fs.mkdirSync(modeResults, { recursive: true });

async function list(suffix) {
  const response = await fetch(`${base}/${suffix}`, { signal: AbortSignal.timeout(15000) });
  assert.equal(response.status, 200, `API HTTP status: ${suffix}`);
  const body = await response.json();
  assert.equal(body.code, 200, `API result code: ${suffix}`);
  assert.ok(Array.isArray(body.data), `API array: ${suffix}`);
  return body.data;
}
async function postList(suffix, payload) {
  const response = await fetch(`${base}/${suffix}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(15000),
  });
  assert.equal(response.status, 200, `API HTTP status: ${suffix}`);
  const body = await response.json();
  assert.equal(body.code, 200, `API result code: ${suffix}`);
  assert.ok(Array.isArray(body.data), `API array: ${suffix}`);
  return body.data;
}
async function soap(envelope) {
  return fetch(`${base}/webservice/order`, {
    method: 'POST',
    headers: { 'Content-Type': 'text/xml; charset=utf-8' },
    body: envelope,
    signal: AbortSignal.timeout(15000),
  });
}
const identity = rows => rows.map(x => [x.id, x.publishUri, x.classPath, x.jarFileId]).sort();
async function scenario(name, action) {
  await action();
  cases.push(name);
  console.log(`SANDBOX_SCENARIO_PASS ${mode}:${name}`);
}

(async () => {
  let browser;
  let context;
  let page;
  let primaryError;
  try {
    browser = await chromium.launch({ headless: true });
    context = await browser.newContext({
      locale: 'zh-TW',
      serviceWorkers: 'block',
      recordVideo: { dir: modeResults },
    });
    page = await context.newPage();
    const errors = [];
    page.on('pageerror', e => errors.push(e.message));
    const [endpoints, controllers] = await Promise.all([list('ws/getEndpoints'), list('api/getControllers')]);
    if (mode !== 'main') {
      assert.equal(endpoints.length, 3);
      assert.equal(controllers.length, mode === 'zero' ? 0 : 4);
      assert.deepEqual(endpoints.map(x => x.publishUri).sort(), ['qa-ep-1', 'qa-ep-2', 'qa-ep-3']);
      assert.deepEqual(controllers.map(x => x.publishUri).sort(), mode === 'zero' ? [] : ['qa-rf-1', 'qa-rf-2', 'qa-rf-3', 'qa-rf-4']);
    }
    if (mode === 'main') await scenario('order-api-wsdl-mocks-and-soap', async () => {
      const orderEndpoints = endpoints.filter(x => x.publishUri === 'order');
      assert.equal(orderEndpoints.length, 1, 'order Endpoint must be unique');
      assert.equal(orderEndpoints[0].beanName, 'orderWebServiceImpl');
      assert.equal(orderEndpoints[0].classPath, 'com.sample.order.webservice.impl.OrderWebServiceImpl');
      assert.equal(orderEndpoints[0].isActive, true);
      assert.ok(orderEndpoints[0].jarFileId, 'order Endpoint must reference a JAR');

      const mocks = await postList('common/getResponseList', { publishUri: 'order', serviceType: 'ENDPOINT' });
      const expectedMocks = new Map([
        ['getOrder\0A001', '<GetOrderResponse xmlns="http://order.sample.com/"><orderId>A001</orderId><customerName>王小明</customerName><status>SHIPPED</status><totalAmount>1280.00</totalAmount><orderDate>2026-11-01</orderDate></GetOrderResponse>'],
        ['getOrderStatus\0A001', '<GetOrderStatusResponse xmlns="http://order.sample.com/"><orderId>A001</orderId><status>SHIPPED</status><updatedAt>2026-11-02T10:30:00</updatedAt></GetOrderStatusResponse>'],
      ]);
      for (const [key, content] of expectedMocks) {
        const [method, condition] = key.split('\0');
        const rows = mocks.filter(x => x.method === method && x.condition === condition);
        assert.equal(rows.length, 1, `${method}/${condition} Mock must be unique`);
        assert.equal(rows[0].responseContent, content);
        assert.equal(rows[0].isActive, true);
      }

      const wsdl = await fetch(`${base}/webservice/order?wsdl`, { signal: AbortSignal.timeout(15000) });
      assert.equal(wsdl.status, 200);
      const wsdlText = await wsdl.text();
      assert.match(wsdlText, /targetNamespace=["']http:\/\/order\.sample\.com\/["']/);
      assert.match(wsdlText, /<[^>]*operation\s+name=["']getOrder["']/);
      assert.match(wsdlText, /<[^>]*operation\s+name=["']getOrderStatus["']/);

      const envelope = (operation, orderId) => `<soapenv:Envelope xmlns:soapenv="http://schemas.xmlsoap.org/soap/envelope/" xmlns:ord="http://order.sample.com/"><soapenv:Header/><soapenv:Body><ord:${operation}Request><ord:orderId>${orderId}</ord:orderId></ord:${operation}Request></soapenv:Body></soapenv:Envelope>`;
      const getOrder = await soap(envelope('GetOrder', 'A001'));
      assert.equal(getOrder.status, 200);
      // Parse the SOAP Envelope and compare the Body response element (namespace,
      // name, every child field and value) with the seeded Mock; prefixes are not fixed.
      assertSoapSuccess(await getOrder.text(), expectedMocks.get('getOrder\0A001'), 'getOrder/A001');
      const getStatus = await soap(envelope('GetOrderStatus', 'A001'));
      assert.equal(getStatus.status, 200);
      assertSoapSuccess(await getStatus.text(), expectedMocks.get('getOrderStatus\0A001'), 'getOrderStatus/A001');
      const fault = await soap(envelope('GetOrder', 'B999'));
      assert.equal(fault.status, 500);
      // faultcode is a QName (prefix optional, may carry xmlns attributes): local part must be
      // exactly Server; faultstring element text must equal the full message.
      assertSoapFault(await fault.text(), 'No active mock response: publishUri=order, method=getOrder, condition=B999', 'getOrder/B999');
    });
    await scenario('real-parallel-lists', async () => {
      for (let batch = 0; batch < 16; batch++) {
        await Promise.all(Array.from({ length: 16 }, async (_, i) => {
          const endpoint = i % 2 === 0;
          const actual = await list(endpoint ? 'ws/getEndpoints' : 'api/getControllers');
          assert.deepEqual(identity(actual), identity(endpoint ? endpoints : controllers), 'concurrent query must retain service type and identifiers');
        }));
      }
    });
    await page.goto(`${base}/endpoint/`, { waitUntil: 'networkidle' });
    if (mode === 'main') await scenario('order-endpoint-visible-and-active', async () => {
      const row = page.getByTestId('row-order');
      await expect(row).toBeVisible();
      await expect(row).toContainText('orderWebServiceImpl');
      await expect(row).toContainText('com.sample.order.webservice.impl.OrderWebServiceImpl');
      await expect(row.getByRole('checkbox', { name: 'order 狀態' })).toBeChecked();
      await expect(page.getByTestId('mock-count-order')).toContainText('2 筆');
    });
    const check = async type => {
      await expect(page.getByTestId('nav-count-endpoints')).toHaveText(String(endpoints.length));
      await expect(page.getByTestId('nav-count-controllers')).toHaveText(String(controllers.length));
      const expected = type === 'ep' ? endpoints : controllers;
      const rows = page.locator('tbody tr[data-testid^="row-"]');
      if (expected.length <= 10) await expect(rows).toHaveCount(expected.length);
      const rendered = await rows.evaluateAll(nodes => nodes.map(n => n.getAttribute('data-testid')));
      for (const id of rendered) assert.ok(expected.some(x => id === `row-${x.publishUri}`), `foreign row: ${id}`);
      if (mode !== 'main') for (const item of expected) await expect(page.getByTestId(`row-${item.publishUri}`)).toBeVisible();
      if (type === 'ep') await expect(page.getByTestId('stat-全部服務')).toHaveText(String(endpoints.length));
      if (type === 'rf' && mode === 'zero') {
        await expect(page.getByRole('heading', { name: 'RESTful API', exact: true })).toBeVisible();
        await expect(page.getByText('還沒有任何 RESTful 服務', { exact: true })).toBeVisible();
      }
    };
    await scenario('real-sidebar-list-consistency', async () => {
      await check('ep');
      const nav = page.getByRole('navigation', { name: '主選單' });
      for (let round = 0; round < 8; round++) {
        await nav.getByRole('link', { name: /^RESTful API/ }).click();
        await check('rf');
        await nav.getByRole('link', { name: /^SOAP Endpoint/ }).click();
        await check('ep');
      }
    });
    await scenario('rapid-navigation-and-zero-boundary', async () => {
      const nav = page.getByRole('navigation', { name: '主選單' });
      for (let i = 0; i < 12; i++) await nav.getByRole('link', { name: i % 2 ? /^SOAP Endpoint/ : /^RESTful API/ }).click();
      await check('ep');
      await nav.getByRole('link', { name: /^RESTful API/ }).click();
      await check('rf');
      assert.deepEqual(errors, [], 'browser runtime errors');
    });
    const screenshot = await page.screenshot({ fullPage: true });
    fs.writeFileSync(path.join(output, `${mode}-passed.png`), screenshot);
    fs.writeFileSync(path.join(modeResults, `${mode}-passed.png`), screenshot);
    fs.writeFileSync(path.join(output, `${mode}.json`), JSON.stringify({ mode, base, scenarios: cases, passed: cases.length }));
  } catch (error) {
    primaryError = error;
    if (page) {
      await page.screenshot({ fullPage: true }).then(screenshot => {
        fs.writeFileSync(path.join(output, `${mode}-failed.png`), screenshot);
        fs.writeFileSync(path.join(modeResults, `${mode}-failed.png`), screenshot);
      }).catch(() => {});
    }
    throw error;
  } finally {
    let closeError;
    if (context) {
      try {
        await context.close();
      } catch (error) {
        closeError = error;
        console.error(`SANDBOX_CONTEXT_CLOSE_FAILED ${error.message}`);
      }
    }
    if (browser) {
      try {
        await browser.close();
      } catch (error) {
        closeError ||= error;
        console.error(`SANDBOX_BROWSER_CLOSE_FAILED ${error.message}`);
      }
    }
    if (!primaryError && closeError) throw closeError;
  }
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
