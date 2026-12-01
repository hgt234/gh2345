# Application Packaging Governance

Dec 1, 2026 · @KITS

## Purpose and scope

From go-live, every approved application reaches a laptop as a tested, owned package delivered by Intune, not installed by hand with local admin rights. This standard sets who approves, who owns and who supports each application, and what EUC commits to deliver.

In Citrix, an application was installed once on a managed image and every user inherited it. On local laptops, every device is its own install target. Users already cannot install software themselves, but today installs are a mix of Intune and hand installs, with informal intake and no written packaging rules. As the endpoint count grows, every gap multiplies: inconsistent versions, slow delivery, and no record of what was installed or how. The aim is a packaging factory: repeatable, self-documenting, and fast enough that nobody needs a workaround.

**In scope:** all Windows applications installed on corporate laptops, whether new requests, updates, or apps migrating from Citrix.

**Out of scope:** application functional support, license procurement, management of license group membership, and web or SaaS apps that need no local install.

## Policy principles

1. **No local admin.** Users do not receive local administrator rights to install or update software. Developers are excluded, and approved exceptions apply. Every approved app is delivered by Intune or the approved RMM tool.
2. **One wrapper.** Every Windows install is wrapped in the PSADT 4.x toolkit, so users see the same prompts and support teams find the same logs on every app.
3. **Clean build systems.** Packages are built on clean, single-use systems (local Hyper-V checkpoints or org-hosted packaging VMs), reverted after every package.
4. **The code is the documentation.** Install scripts, detection logic and metadata live in the package repo. Installers and Intune content live on the filer (XYZ) in a matching path. Nothing exists only on a packager's laptop.
5. **Every app has an owner.** No package is built without a named app owner, technical owner and support team.
6. **EUC delivers; it does not support the application.** EUC owns getting the app onto the device. How the app works is the owner's and support team's responsibility.
7. **Humans approve what AI drafts.** AI tooling speeds up package creation; a packager reviews, tests and is accountable for every package.
8. **Packaging is the default.** Manual installs are an exception, allowed only for small user counts where packaging does not pay back.

## Roles and responsibilities

EUC is accountable for delivering the app to the device. Everything about the app itself stays with the business owner.

| Role | Who | Responsible for |
| --- | --- | --- |
| App owner (requestor) | Business lead who needs the app | Business case, funding and licenses, UAT and written sign-off, raising requests for updates, testing every update |
| Technical owner | Named technical contact (vendor, app team or power user) | Install requirements, configuration, dependencies, answering packager questions |
| Support team | Named team on the ticket | Application functional support after go-live; first contact for app defects |
| Approver | **TBD** (e.g. an application governance board) | Approving requests before EUC sees them; approving exceptions |
| EUC packaging team | EUC | Packaging, Intune delivery, packaging defects, standards, the template and repo |
| EUC lead | EUC manager | Approving Required deployments, exceptions to the standard, SLA reporting |
| ITSM | Service management | ServiceNow forms and workflows, including license group access requests |
| Change management | CAB | Change records where policy requires them |

### RACI

R = Responsible, A = Accountable, C = Consulted, I = Informed.

| Activity | App owner | Tech owner | Approver | EUC | ITSM | Support |
| --- | --- | --- | --- | --- | --- | --- |
| Submit request with required information | A/R | C | I | I |  |  |
| Approve request | C |  | A/R | I |  |  |
| Build and test package | C | C |  | A/R |  |  |
| UAT and sign-off | A/R | C |  | C |  | I |
| Production deployment | I |  |  | A/R |  | I |
| License group membership | A |  |  |  | R |  |
| Application support | I | C |  |  |  | A/R |
| Updates and their testing | A/R | C | I | R (packaging) |  |  |
| Retirement | A/R | C | I | R (removal) |  | I |

## Package tiers and the small-app exception

Most requests are standard packages with a 5 business day SLA; complex packages get a date at triage; small apps may stay manual if packaging will not pay back.

| Tier | What qualifies | Commitment |
| --- | --- | --- |
| Standard | MSI or well-behaved installer, documented silent install, no unusual dependencies | 5 business days from approval |
| Complex | Custom or legacy installers, drivers, services, license activation, several components, backend config | Delivery date agreed with the owner at triage |
| Manual (exception) | Under 10 users and packaging does not pay back | Hand install by support through a controlled elevation process; logged on the ticket |

### When a small app should still be packaged

The under-10-user threshold is a starting point, not a rule (**TBD**). Package it anyway when any of these applies:

- The manual install takes long or needs specialist knowledge
- The app needs admin rights to update, so every update becomes another manual visit
- Devices will be refreshed or rebuilt, so the install will be repeated
- There is a security or compliance requirement on the app
- The user count is expected to grow

Manual installs still need an owner, a support team and an approved request. They do not justify giving users local admin rights.

## Deployment and access model

Who can install an app depends on its license; how it gets there is always Intune.

| App type | Who gets it | How | Who controls access |
| --- | --- | --- | --- |
| Approved freeware | All users | Available in Company Portal | Approver (by approving the app) |
| Licensed | Members of the app's directory group | Available in Company Portal to that group | App owner, through an ITSM workflow |
| Required (mandatory) | A defined group | Pushed with a deadline, piloted first | EUC lead approves; change record raised |

**Licensed apps.** EUC does not own license group membership. Before go-live, the app owner works with ITSM to set up a request workflow (for example a ServiceNow catalogue item with owner approval) that adds users to the group. EUC delivers the app to whoever is in the group. This keeps license compliance with the people who pay for the licenses.

**Required installs** are the exception. They interrupt users and can affect every device at once, so each needs EUC approval, a pilot group and a change record.

## Request lifecycle, SLA and gates

Every request moves through six stages, and each gate has a named owner. Work that has not passed approval is not visible to the packaging team.

| Stage | Gate to leave the stage | Gate owner |
| --- | --- | --- |
| 1. Request | Request submitted in ServiceNow with all required information | App owner |
| 2. Approval | Approved by the approver (TBD); only then routed to EUC | Approver |
| 3. Triage | Information complete, tier assigned, source media verified | EUC packager |
| 4. Build and test | Install, uninstall and upgrade pass on the Intune test group; peer review done | EUC packager |
| 5. UAT | Written sign-off from the app owner on the ticket | App owner |
| 6. Release | Change approved where required; production assignment set; support handed over | EUC |

### SLA rules

- The 5 business day SLA for standard packages starts when the request is **approved**, not when it is submitted.
- The clock **pauses** whenever the ticket waits on the requestor: missing information, unavailable testers, or UAT in progress.
- UAT time is the owner's. The default window is 5 business days. If it lapses without a response the package is not deployed, and after a second lapse the request is closed.
- Complex packages carry the date agreed at triage instead of the standard SLA.

### What the requestor must provide

App name and version, business justification, owner, technical owner and support team, license model, target audience or license group, expected user count, source media or official download, install documentation, dependencies, required configuration, and named UAT testers. Incomplete requests are returned, not guessed at.

## Change control, updates and retirement

An app's whole life stays with its owner: updates and retirement are requests like any other.

**Change control.** Freeware and licensed apps made *Available* follow a standard (pre-approved) change where the client's change policy allows. Any *Required* deployment, or any change that affects all users, needs a normal change and EUC lead approval.

**Updates.** The app owner is responsible for tracking vendor releases, requesting updates and testing them in UAT. EUC packages the new version from the existing repo entry and uses Intune supersedence to replace the old one. Security-critical updates may be expedited by EUC with the owner informed.

**Vendor auto-update.** Disabled by default so versions stay controlled, unless the owner and EUC agree the vendor updater is trusted and works without admin rights.

**Retirement.** When an app is no longer needed, the owner raises a retirement request. EUC removes it with an Intune uninstall assignment, then archives the repo folder and filer content.

**Ownership review.** Once a year each app owner confirms the app is still needed and the owner, technical owner and support team are still correct. Apps with no confirmed owner are flagged for retirement.

## AI-assisted packaging and the self-documenting repo

An AI skill drafts each package's script, detection logic and Intune settings; a packager reviews, tests and owns the result. This is how the team gets high volume without lowering quality.

**Controls**

- **Human in the loop.** No AI-drafted package reaches the test group without a packager's review against the checklist in the playbook, and no package reaches production without a second packager's peer review in the repo.
- **Data handling.** The AI skill runs on the company work account and follows the approved data input rules. License keys, credentials and personal data are never entered; internal hostnames are allowed. Use of the tool must match the client's AI acceptable-use policy (**TBD**: confirm the approved tool and tenant).
- **Traceability.** The unedited AI output is saved with each package, so reviewers can see what was generated and what a human changed.
- **Complex installers.** Custom or legacy installers are led by an experienced packager; the AI tool assists but does not drive.

**The repo is the documentation.** Each app has one folder in the package repo holding the install script, detection, requirements, Intune metadata, AI output, test results and a short readme. The matching installers and Intune content sit on the filer (XYZ) under the same vendor, app and version path. There is no separate document to keep up to date, so the record cannot drift from what is deployed.

**Growing automation.** Intune app creation and assignment are manual today. As the process settles, the repo metadata will drive more of the Intune setup automatically, reducing manual steps and errors.

## Metrics and open decisions

EUC reports these monthly from ServiceNow and Intune so leadership can see throughput and quality. Targets are set by the governance board once three months of baseline data exist.

| Metric | Source | Shows |
| --- | --- | --- |
| Requests received, approved, delivered | ServiceNow | Demand and throughput |
| SLA met (standard packages) | ServiceNow, excluding paused time | Delivery speed |
| Average time waiting on requestor | ServiceNow paused time | Where delays sit outside EUC |
| First-time UAT pass rate | ServiceNow | Package quality |
| Install success rate per app | Intune install status | Field reliability |
| Packaged vs manual installs | ServiceNow tier field | Progress away from hand installs |
| Local admin exception requests | ServiceNow | Whether the model is holding |
| Apps without a confirmed owner | Annual review | Ownership health |

### Open decisions

- [ ] Who approves app requests before they reach EUC (the approver role)
- [ ] Final threshold and criteria for the manual-install exception (currently under 10 users)
- [ ] Controlled elevation process for manual installs and the tool used
- [ ] Approved AI tool and tenant for the AI packaging skill, confirmed against the AI acceptable-use policy
- [ ] Which deployments qualify as standard changes with the CAB
- [ ] Directory group naming standard for license and UAT groups
- [ ] Filer XYZ path and access permissions for the packaging team
- [ ] Default UAT window (proposed 5 business days)
