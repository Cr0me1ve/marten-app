//
//  Generated code. Do not modify.
//  source: v2/hcore/desktop_route.proto
//
// @dart = 2.12

// ignore_for_file: annotate_overrides, camel_case_types, comment_references
// ignore_for_file: constant_identifier_names, library_prefixes
// ignore_for_file: non_constant_identifier_names, prefer_final_fields
// ignore_for_file: unnecessary_import, unnecessary_this, unused_import

import 'dart:core' as $core;

import 'package:protobuf/protobuf.dart' as $pb;

class DesktopRouteState extends $pb.ProtobufEnum {
  static const DesktopRouteState DESKTOP_ROUTE_UNKNOWN = DesktopRouteState._(0, _omitEnumNames ? '' : 'DESKTOP_ROUTE_UNKNOWN');
  static const DesktopRouteState DESKTOP_ROUTE_ACTIVE = DesktopRouteState._(1, _omitEnumNames ? '' : 'DESKTOP_ROUTE_ACTIVE');
  static const DesktopRouteState DESKTOP_ROUTE_TUN_FAILED = DesktopRouteState._(2, _omitEnumNames ? '' : 'DESKTOP_ROUTE_TUN_FAILED');
  static const DesktopRouteState DESKTOP_ROUTE_CORE_STOPPED = DesktopRouteState._(3, _omitEnumNames ? '' : 'DESKTOP_ROUTE_CORE_STOPPED');
  static const DesktopRouteState DESKTOP_ROUTE_SUPERSEDED = DesktopRouteState._(4, _omitEnumNames ? '' : 'DESKTOP_ROUTE_SUPERSEDED');
  static const DesktopRouteState DESKTOP_ROUTE_PROXY_ONLY = DesktopRouteState._(5, _omitEnumNames ? '' : 'DESKTOP_ROUTE_PROXY_ONLY');

  static const $core.List<DesktopRouteState> values = <DesktopRouteState> [
    DESKTOP_ROUTE_UNKNOWN,
    DESKTOP_ROUTE_ACTIVE,
    DESKTOP_ROUTE_TUN_FAILED,
    DESKTOP_ROUTE_CORE_STOPPED,
    DESKTOP_ROUTE_SUPERSEDED,
    DESKTOP_ROUTE_PROXY_ONLY,
  ];

  static final $core.Map<$core.int, DesktopRouteState> _byValue = $pb.ProtobufEnum.initByValue(values);
  static DesktopRouteState? valueOf($core.int value) => _byValue[value];

  const DesktopRouteState._($core.int v, $core.String n) : super(v, n);
}


const _omitEnumNames = $core.bool.fromEnvironment('protobuf.omit_enum_names');
