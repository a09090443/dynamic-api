'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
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
      const getOrderText = await getOrder.text();
      for (const value of ['A001', 'SHIPPED', '1280.00']) assert.ok(getOrderText.includes(value), `getOrder response missing ${value}`);
      const getStatus = await soap(envelope('GetOrderStatus', 'A001'));
      assert.equal(getStatus.status, 200);
      const getStatusText = await getStatus.text();
      for (const value of ['SHIPPED', '2026-11-02T10:30:00']) assert.ok(getStatusText.includes(value), `getOrderStatus response missing ${value}`);
      const fault = await soap(envelope('GetOrder', 'B999'));
      assert.equal(fault.status, 500);
      const faultText = await fault.text();
      // SOAP 1.1 faultcode may carry namespace declarations and a QName prefix
      // (e.g. <faultcode xmlns:SOAP-ENV="...">SOAP-ENV:Server</faultcode>); the
      // local part must still be exactly Server.
      assert.match(faultText, /<faultcode\b[^>]*>\s*(?:[\w.-]+:)?Server\s*<\/faultcode>/);
      assert.ok(faultText.includes('No active mock response: publishUri=order, method=getOrder, condition=B999'));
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
