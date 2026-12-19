# static-site-aws

A résumé page with a visitor counter on AWS, released from GitHub Actions: staging on merge, production by hand.

- `site/`: the page. `config.js` is not here; the deploy writes it.
- `function/`: the Lambda behind `POST /visit`.
- Tests: `python3 -m unittest discover -s tests`

## Releasing

1. A pull request runs the tests and shows what AWS would change.
2. Merging deploys that commit to staging and marks it as passed.
   The counter is released to 10% of requests for 5 minutes first; an alarm rolls it back.
3. Run the **production** workflow with the 12 characters of a passed commit. An older one is a rollback.
