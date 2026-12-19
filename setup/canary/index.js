// The hourly check of production, run by CloudWatch Synthetics. Throwing is a failed run.
// The counter request is a probe: it reads the count and adds nothing.
exports.handler = async () => {
  const { SITE_URL, API_URL } = process.env;
  const get = (url, options) => fetch(url, { ...options, signal: AbortSignal.timeout(15000) });

  const page = await get(`${SITE_URL}/`);
  if (!page.ok || !(await page.text()).includes('id="count"')) {
    throw new Error(`the page is not being served (status ${page.status})`);
  }

  const visit = await get(`${API_URL}/visit`, { method: "POST", headers: { "x-probe": "1" } });
  if (!visit.ok) throw new Error(`counter answered ${visit.status}`);
  const { count } = await visit.json();
  if (!Number.isInteger(count)) throw new Error("counter answered with no count");
};
