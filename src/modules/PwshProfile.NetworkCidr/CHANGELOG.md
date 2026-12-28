# PwshProfile.NetworkCidr changelog

## [1.0.1] - 2026-12-28

- Reject shorthand, octal and hexadecimal IPv4 input. Values such as
  `010.0.0.1/8` previously produced a different network without any error.

## [1.0.0] - 2026-08-26

- Initial release with provider-aware IPv4 subnet calculations and splitting.
