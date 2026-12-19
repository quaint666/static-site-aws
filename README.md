# static-site-aws

A résumé page with a visitor counter on AWS, released from GitHub Actions: staging on merge, production by hand.

- `site/`: the page. `config.js` is not here; the deploy writes it.
- `function/`: the Lambda behind `POST /visit`.
- Tests: `python3 -m unittest discover -s tests`
