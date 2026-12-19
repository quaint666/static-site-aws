// config.js is written at deploy time and is the only file that differs between staging and production.
fetch(`${window.CONFIG.apiUrl}/visit`, { method: "POST" })
  .then((response) => {
    if (!response.ok) throw new Error(`counter answered ${response.status}`);
    return response.json();
  })
  .then(({ count, build }) => {
    document.getElementById("count").textContent = count;
    document.getElementById("build").textContent = build;
  })
  .catch((error) => {
    console.error(error);
    document.getElementById("count").textContent = "unavailable";
  });
