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

import 'package:fixnum/fixnum.dart' as $fixnum;
import 'package:protobuf/protobuf.dart' as $pb;

import 'desktop_route.pbenum.dart';

export 'desktop_route.pbenum.dart';

class DesktopRouteRecoveryRequest extends $pb.GeneratedMessage {
  factory DesktopRouteRecoveryRequest({
    $fixnum.Int64? generation,
    $core.bool? refreshTransport,
  }) {
    final $result = create();
    if (generation != null) {
      $result.generation = generation;
    }
    if (refreshTransport != null) {
      $result.refreshTransport = refreshTransport;
    }
    return $result;
  }
  DesktopRouteRecoveryRequest._() : super();
  factory DesktopRouteRecoveryRequest.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory DesktopRouteRecoveryRequest.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'DesktopRouteRecoveryRequest', package: const $pb.PackageName(_omitMessageNames ? '' : 'hcore'), createEmptyInstance: create)
    ..a<$fixnum.Int64>(1, _omitFieldNames ? '' : 'generation', $pb.PbFieldType.OU6, defaultOrMaker: $fixnum.Int64.ZERO)
    ..aOB(2, _omitFieldNames ? '' : 'refreshTransport')
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  DesktopRouteRecoveryRequest clone() => DesktopRouteRecoveryRequest()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  DesktopRouteRecoveryRequest copyWith(void Function(DesktopRouteRecoveryRequest) updates) => super.copyWith((message) => updates(message as DesktopRouteRecoveryRequest)) as DesktopRouteRecoveryRequest;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static DesktopRouteRecoveryRequest create() => DesktopRouteRecoveryRequest._();
  DesktopRouteRecoveryRequest createEmptyInstance() => create();
  static $pb.PbList<DesktopRouteRecoveryRequest> createRepeated() => $pb.PbList<DesktopRouteRecoveryRequest>();
  @$core.pragma('dart2js:noInline')
  static DesktopRouteRecoveryRequest getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<DesktopRouteRecoveryRequest>(create);
  static DesktopRouteRecoveryRequest? _defaultInstance;

  @$pb.TagNumber(1)
  $fixnum.Int64 get generation => $_getI64(0);
  @$pb.TagNumber(1)
  set generation($fixnum.Int64 v) { $_setInt64(0, v); }
  @$pb.TagNumber(1)
  $core.bool hasGeneration() => $_has(0);
  @$pb.TagNumber(1)
  void clearGeneration() => clearField(1);

  @$pb.TagNumber(2)
  $core.bool get refreshTransport => $_getBF(1);
  @$pb.TagNumber(2)
  set refreshTransport($core.bool v) { $_setBool(1, v); }
  @$pb.TagNumber(2)
  $core.bool hasRefreshTransport() => $_has(1);
  @$pb.TagNumber(2)
  void clearRefreshTransport() => clearField(2);
}

class DesktopRouteRecoveryStatus extends $pb.GeneratedMessage {
  factory DesktopRouteRecoveryStatus({
    $fixnum.Int64? generation,
    DesktopRouteState? state,
    $core.bool? transportRefreshed,
  }) {
    final $result = create();
    if (generation != null) {
      $result.generation = generation;
    }
    if (state != null) {
      $result.state = state;
    }
    if (transportRefreshed != null) {
      $result.transportRefreshed = transportRefreshed;
    }
    return $result;
  }
  DesktopRouteRecoveryStatus._() : super();
  factory DesktopRouteRecoveryStatus.fromBuffer($core.List<$core.int> i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromBuffer(i, r);
  factory DesktopRouteRecoveryStatus.fromJson($core.String i, [$pb.ExtensionRegistry r = $pb.ExtensionRegistry.EMPTY]) => create()..mergeFromJson(i, r);

  static final $pb.BuilderInfo _i = $pb.BuilderInfo(_omitMessageNames ? '' : 'DesktopRouteRecoveryStatus', package: const $pb.PackageName(_omitMessageNames ? '' : 'hcore'), createEmptyInstance: create)
    ..a<$fixnum.Int64>(1, _omitFieldNames ? '' : 'generation', $pb.PbFieldType.OU6, defaultOrMaker: $fixnum.Int64.ZERO)
    ..e<DesktopRouteState>(2, _omitFieldNames ? '' : 'state', $pb.PbFieldType.OE, defaultOrMaker: DesktopRouteState.DESKTOP_ROUTE_UNKNOWN, valueOf: DesktopRouteState.valueOf, enumValues: DesktopRouteState.values)
    ..aOB(3, _omitFieldNames ? '' : 'transportRefreshed')
    ..hasRequiredFields = false
  ;

  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.deepCopy] instead. '
  'Will be removed in next major version')
  DesktopRouteRecoveryStatus clone() => DesktopRouteRecoveryStatus()..mergeFromMessage(this);
  @$core.Deprecated(
  'Using this can add significant overhead to your binary. '
  'Use [GeneratedMessageGenericExtensions.rebuild] instead. '
  'Will be removed in next major version')
  DesktopRouteRecoveryStatus copyWith(void Function(DesktopRouteRecoveryStatus) updates) => super.copyWith((message) => updates(message as DesktopRouteRecoveryStatus)) as DesktopRouteRecoveryStatus;

  $pb.BuilderInfo get info_ => _i;

  @$core.pragma('dart2js:noInline')
  static DesktopRouteRecoveryStatus create() => DesktopRouteRecoveryStatus._();
  DesktopRouteRecoveryStatus createEmptyInstance() => create();
  static $pb.PbList<DesktopRouteRecoveryStatus> createRepeated() => $pb.PbList<DesktopRouteRecoveryStatus>();
  @$core.pragma('dart2js:noInline')
  static DesktopRouteRecoveryStatus getDefault() => _defaultInstance ??= $pb.GeneratedMessage.$_defaultFor<DesktopRouteRecoveryStatus>(create);
  static DesktopRouteRecoveryStatus? _defaultInstance;

  @$pb.TagNumber(1)
  $fixnum.Int64 get generation => $_getI64(0);
  @$pb.TagNumber(1)
  set generation($fixnum.Int64 v) { $_setInt64(0, v); }
  @$pb.TagNumber(1)
  $core.bool hasGeneration() => $_has(0);
  @$pb.TagNumber(1)
  void clearGeneration() => clearField(1);

  @$pb.TagNumber(2)
  DesktopRouteState get state => $_getN(1);
  @$pb.TagNumber(2)
  set state(DesktopRouteState v) { setField(2, v); }
  @$pb.TagNumber(2)
  $core.bool hasState() => $_has(1);
  @$pb.TagNumber(2)
  void clearState() => clearField(2);

  @$pb.TagNumber(3)
  $core.bool get transportRefreshed => $_getBF(2);
  @$pb.TagNumber(3)
  set transportRefreshed($core.bool v) { $_setBool(2, v); }
  @$pb.TagNumber(3)
  $core.bool hasTransportRefreshed() => $_has(2);
  @$pb.TagNumber(3)
  void clearTransportRefreshed() => clearField(3);
}


const _omitFieldNames = $core.bool.fromEnvironment('protobuf.omit_field_names');
const _omitMessageNames = $core.bool.fromEnvironment('protobuf.omit_message_names');
