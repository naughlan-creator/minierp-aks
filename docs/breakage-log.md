## Issue 1: EF Core package incompatible with the target framework (NU1202)
Symptom: NU1202 when adding the EF Core package
Cause: with no version given, the CLI took the latest package (11.0.0), which targets a newer framework
Fix: pinned 10.0.15 to match the LTS target framework
In Production: pin exact versions, and manage them in one place with Directory.Packages.props, so the build doesn't drift

## Issue 2: Valid SQL rejected by sqlcmd (PowerShell 5.1 quoting)
Symptom: Msg 102 Incorrect syntax near 'SELECT' from a query that was valid.
What I checked: the query itself was fine, so the problem was in how the command line reached sqlcmd
Cause: Windows Powershell 5.1 doesn't pass nested double quotes through to native programs correctly
Fix: only single quotes inside the command, with password passed through SQLCMDPASSWORD.
Lesson: keep scripts for the drills in bash files, or use Powershell 7, so they behave the same everywhere.

## Issue 3: Invoice endpoint returned 500 (retry strategy vs user transaction)
Symptom: 500 status code when trying to get the invoice for an order with Docker logs showing: "The configured execution strategy 'SqlServerRetryingExecutionStrategy' does not support user-initiated transactions."
Cause: EnableRetryOnFailure retries an operation when SQL server has a temporary fault. But EF can't safely retry one statement in  the middle of the transaction, because the earlier statements may have been rolled back. So it refuses to run the transaction at all.
Fix: hand EF the whole unit of work so it can retry it from the beginning.

## Issue 4: Documents volume access denied (non-root container)
Symptom: 503 status code when trying to create an order : "Access to the path '/data/documents/local' is denied."
Cause: The directory is owned by root user and the app runs as uid 1654 due to the least privilege rule. So docker created the empty volume as root because nothing in the image said otherwise.
Fix: in the runtime stage of the Dockerfile, before USER $APP_UID i added mkdir command and changed owner of the directory to $APP_UID like this: "RUN mkdir -p /data/documents && chown $APP_UID:$APP_UID /data/documents" 

## Issue 5: AKS create failed (vCPU quota)
AKS create failed: ErrCode_InsufficientVCPUQuota. 
Symptom: 400 on cluster create; every other resource succeeded. Checked: az vm list-usage showed a DSv5 family limit of 0 in uksouth. 
Cause: per-family regional vCPU quotas; new subscriptions start low. Sizing must include surge nodes (max_surge), not just the node count. 
Fix: quota request to 10 vCPUs. 
In production: check quota as part of landing-zone or subscription vending, alert on quota usage, and include upgrade surge in capacity planning.

## Issue 6: CI push failed after a rebuild (stale ACR_NAME)
Symptom: The resource with name '...' ... could not be found on az acr login
Cause: Stale ACR_NAME
Fix: Update the variable : "gh variable set ACR_NAME --body (terraform output -raw acr_name)"

## Issue 7: AKS create failed (zone not supported)
Symptom: AvailabilityZoneNotSupported.
Fix: checked the list vm skus with AZ supported and added returned AZs to var.zones in terraform manifests

## Issue 8: Workflow failed at startup (invalid action ref)
Symptom: a startup failure after 0 seconds. gh run list showed it was the invalid uses: ref.
fix: looked up the release's commit SHA and added it to the workflow

## Issue 9: CI Azure login failed (OIDC subject mismatch)
Symptom: the present subject included the immutable IDs.
Fix: put the new subject in locals instead of the resource
Lesson: read what the plan changes, not just the count