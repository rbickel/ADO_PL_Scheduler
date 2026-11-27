# Azure DevOps Branch Scheduler

This pipeline checks Azure Repos pushes for recently updated branches and queues
an existing pipeline once for each matching branch. It uses push/ref-update
timestamps, not commit dates.

## Setup

1. Put `ado_pl_scheduler.yml` in an Azure Repos Git repository.
2. Create a separate Azure Pipeline for this YAML file. The scheduler and target
   pipeline must be in the same project and use the same repository.
3. Set the `targetPipelineId` parameter to the target pipeline's definition ID.
   The default is `0`, which deliberately fails until configured. Do not select
   the scheduler itself.
4. Ensure the target pipeline's YAML and templates exist on every branch the
   scheduler may queue.
5. Set the schedule branch to the branch that contains this scheduler YAML
   (currently `main`) and adjust `branchFilters` if needed.
6. Configure the scheduler Build Service permissions described below.

## Permissions

The scheduler runs as its project's Build Service identity (for example,
`scheduler Build Service (rbkl-dn)`). Grant that identity:

- **Read** on the Azure Repos repository containing the branches.
- **View build pipeline** and **Queue builds** on the target pipeline.

The pipeline uses `System.AccessToken` for Azure DevOps REST and CLI calls; no
personal access token is required. If queue requests fail with `TF215106 Access
denied`, check the identity's permissions on the target pipeline, including
whether an inherited **Deny** overrides an **Allow**.

## Schedule and parameters

The default schedule is daily at **01:00 UTC**, which is **02:00 CET**. Azure
Pipelines YAML schedules use UTC and do not adjust for daylight saving time, so
this schedule runs at **03:00 during CEST**.

| Parameter | Default | Description |
| --- | ---: | --- |
| `targetPipelineId` | `0` | Existing target pipeline definition ID; set this before running. |
| `lookbackMinutes` | `1440` | Push lookback period. `1440` minutes is 24 hours. Manual runs can override it. |
| `branchFilters` | `/branch/*`, `/bugs/*`, `/fix/*` | Branch-name patterns to include, without `refs/heads/`. Matching is case-sensitive. |

The scheduled trigger currently runs on `main` every day. `always: true` allows
the scheduler to run even when its own repository has not changed.

Each invocation queues a matching existing branch at most once. Overlapping
lookback windows (for example, manual runs) can queue that branch again. A
lookback shorter than the interval between scheduler runs can miss pushes.
Deleted branches are skipped; a queued target run uses the branch's current tip
when the queue request is processed.

## Tests

Run the local PowerShell tests with:

```powershell
pwsh -NoProfile -File .\tests\Scheduler.Tests.ps1
```

The tests mock Azure DevOps REST and CLI calls; they do not queue real builds.
