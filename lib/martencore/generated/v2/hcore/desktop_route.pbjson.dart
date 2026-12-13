//
//  Generated code. Do not modify.
//  source: v2/hcore/desktop_route.proto
//
// @dart = 2.12

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_final_fields
// ignore_for_file: unnecessary_import, unnecessary_this, unused_import

import 'dart:convert' as $convert;
import 'dart:core' as $core;
import 'dart:typed_data' as $typed_data;

@$core.Deprecated('Use desktopRouteStateDescriptor instead')
const DesktopRouteState$json = {
  '1': 'DesktopRouteState',
  '2': [
    {'1': 'DESKTOP_ROUTE_UNKNOWN', '2': 0},
    {'1': 'DESKTOP_ROUTE_ACTIVE', '2': 1},
    {'1': 'DESKTOP_ROUTE_TUN_FAILED', '2': 2},
    {'1': 'DESKTOP_ROUTE_CORE_STOPPED', '2': 3},
    {'1': 'DESKTOP_ROUTE_SUPERSEDED', '2': 4},
    {'1': 'DESKTOP_ROUTE_PROXY_ONLY', '2': 5},
  ],
};

/// Descriptor for `DesktopRouteState`. Decode as a `google.protobuf.EnumDescriptorProto`.
final $typed_data.Uint8List desktopRouteStateDescriptor = $convert.base64Decode(
    'ChFEZXNrdG9wUm91dGVTdGF0ZRIZChVERVNLVE9QX1JPVVRFX1VOS05PV04QABIYChRERVNLVE'
    '9QX1JPVVRFX0FDVElWRRABEhwKGERFU0tUT1BfUk9VVEVfVFVOX0ZBSUxFRBACEh4KGkRFU0tU'
    'T1BfUk9VVEVfQ09SRV9TVE9QUEVEEAMSHAoYREVTS1RPUF9ST1VURV9TVVBFUlNFREVEEAQSHA'
    'oYREVTS1RPUF9ST1VURV9QUk9YWV9PTkxZEAU=');

@$core.Deprecated('Use desktopRouteRecoveryRequestDescriptor instead')
const DesktopRouteRecoveryRequest$json = {
  '1': 'DesktopRouteRecoveryRequest',
  '2': [
    {'1': 'generation', '3': 1, '4': 1, '5': 4, '10': 'generation'},
    {'1': 'refresh_transport', '3': 2, '4': 1, '5': 8, '10': 'refreshTransport'},
  ],
};

/// Descriptor for `DesktopRouteRecoveryRequest`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List desktopRouteRecoveryRequestDescriptor = $convert.base64Decode(
    'ChtEZXNrdG9wUm91dGVSZWNvdmVyeVJlcXVlc3QSHgoKZ2VuZXJhdGlvbhgBIAEoBFIKZ2VuZX'
    'JhdGlvbhIrChFyZWZyZXNoX3RyYW5zcG9ydBgCIAEoCFIQcmVmcmVzaFRyYW5zcG9ydA==');

@$core.Deprecated('Use desktopRouteRecoveryStatusDescriptor instead')
const DesktopRouteRecoveryStatus$json = {
  '1': 'DesktopRouteRecoveryStatus',
  '2': [
    {'1': 'generation', '3': 1, '4': 1, '5': 4, '10': 'generation'},
    {'1': 'state', '3': 2, '4': 1, '5': 14, '6': '.hcore.DesktopRouteState', '10': 'state'},
    {'1': 'transport_refreshed', '3': 3, '4': 1, '5': 8, '10': 'transportRefreshed'},
  ],
};

/// Descriptor for `DesktopRouteRecoveryStatus`. Decode as a `google.protobuf.DescriptorProto`.
final $typed_data.Uint8List desktopRouteRecoveryStatusDescriptor = $convert.base64Decode(
    'ChpEZXNrdG9wUm91dGVSZWNvdmVyeVN0YXR1cxIeCgpnZW5lcmF0aW9uGAEgASgEUgpnZW5lcm'
    'F0aW9uEi4KBXN0YXRlGAIgASgOMhguaGNvcmUuRGVza3RvcFJvdXRlU3RhdGVSBXN0YXRlEi8K'
    'E3RyYW5zcG9ydF9yZWZyZXNoZWQYAyABKAhSEnRyYW5zcG9ydFJlZnJlc2hlZA==');
