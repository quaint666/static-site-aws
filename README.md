# static-site-aws

A résumé page with a visitor counter on AWS, released from GitHub Actions: staging on merge, production by hand.

- `site/`: the page. `config.js` is not here; the deploy writes it.
- `function/`: the Lambda behind `POST /visit`.
- Tests: `python3 -m unittest discover -s tests`

## Releasing

1. A pull request runs the tests and shows what AWS would change.
2. Merging deploys that commit to staging and marks it as passed.
   The counter is released to 10% of requests for 5 minutes first; an alarm rolls it back.
   If the live counter is itself failing, that alarm would also roll back the fix: run **staging**, then
   **production**, with the `emergency` box.
3. Run the **production** workflow with the 12 characters of a passed commit. An older one is a rollback.

## Capstone

`capstone/` is a separate stack: a load balancer and two private servers that show the production visit
count. The pipeline never touches it. `up.sh` builds it (it bills by the hour), `down.sh` removes it,
`experiment.sh` and `faults/` break it (do not read a fault before you have diagnosed it), and
`restore_drill.sh` restores the production table into a copy and deletes the copy.

## Monitoring

The hourly check of production is stopped (`start_canary = false` in `setup/monitor.tf`).
