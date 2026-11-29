# PwshProfile.EndOfLife changelog

All notable changes to the independently released module are documented here.

## [1.5.0] - 2026-11-29

- Refresh the supported product catalog and tab completion from endoflife.date.
- Added products: `varnish`.
- Lifecycle dates continue to be fetched live when queried.

## [1.4.1] - 2026-11-11

- Treat the listed EOL date as the final supported day, matching Azure Images.
- Evaluate lifecycle boundaries in UTC and parse API dates in an invariant
  format to avoid local-time and culture-dependent differences.

## [1.4.0] - 2026-11-08

- Refresh the supported product catalog and tab completion from endoflife.date.
- Added products: `geoserver`, `nestjs`.
- Lifecycle dates continue to be fetched live when queried.

## [1.3.0] - 2026-11-01

- Refresh the supported product catalog and tab completion from endoflife.date.
- Added products: `git`, `livewire`.
- Lifecycle dates continue to be fetched live when queried.

## [1.2.0] - 2026-10-25

- Refresh the supported product catalog and tab completion from endoflife.date.
- Added products: `dapr`, `jfrog-xray`, `liquibase-secure`, `nura`, `pgadmin`.
- Lifecycle dates continue to be fetched live when queried.

## [1.1.0] - 2026-10-04

- Refresh the supported product catalog and tab completion from endoflife.date.
- Added products: `bind-9`, `ceph`, `chromecast`, `external-dns`, `jira-service-management`, `kiali`, `samba`.
- Lifecycle dates continue to be fetched live when queried.

## [1.0.2] - 2026-09-09

- Refresh the supported product catalog and tab completion from endoflife.date.
- Add the `zerto` and `zookeeper` product identifiers.

## [1.0.1] - 2026-09-07

- Refresh the supported product catalog and tab completion from endoflife.date.
- Fix `-ListProducts` so it uses the generated product list and does not require
  `-ProductName`.

## [1.0.0] - 2026-08-26

- Initial release with `Get-EolInfo`, lifecycle filters, and generated product
  validation.
