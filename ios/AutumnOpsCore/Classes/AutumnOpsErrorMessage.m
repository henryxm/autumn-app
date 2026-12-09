#import "AutumnOpsErrorMessage.h"

@implementation AutumnOpsErrorMessage

+ (NSString *)ofError:(NSError *)error {
  if (!error) return @"操作失败";
  NSString *raw = error.localizedDescription ?: @"";
  NSString *mapped = [self mapBizMessage:raw];
  return mapped.length ? mapped : @"操作失败";
}

+ (NSString *)mapBizMessage:(NSString *)msg {
  NSString *raw = [msg stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (!raw.length) return @"操作失败";

  // 形如 "xxx (403)" → 先剥尾部状态码再映射
  NSRegularExpression *codeSuffix =
      [NSRegularExpression regularExpressionWithPattern:@"\\s*\\(\\d{3}\\)\\s*$" options:0 error:nil];
  NSString *cleaned = [codeSuffix stringByReplacingMatchesInString:raw
                                                           options:0
                                                             range:NSMakeRange(0, raw.length)
                                                      withTemplate:@""];
  cleaned = [cleaned stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
  if (!cleaned.length) cleaned = raw;

  if ([cleaned containsString:@"须由系统管理员在安全配置中首次设置"] ||
      [cleaned containsString:@"运维会话不可初始化"]) {
    return @"清除确认令牌须由系统管理员在 Web 安全配置中首次设置，运维 App 仅可轮换";
  }
  if ([cleaned containsString:@"服务端尚未配置清除确认令牌"] ||
      [cleaned containsString:@"尚未配置清除确认令牌"]) {
    return @"服务端尚未配置清除确认令牌，请由系统管理员在 Web 安全配置中首次设置";
  }
  if ([cleaned containsString:@"原清除确认令牌不正确"]) {
    return @"原清除确认令牌不正确，修改失败";
  }
  if ([cleaned containsString:@"尝试次数过多"]) {
    return [cleaned containsString:@"秒后再试"] ? cleaned : @"尝试次数过多，请稍后再试";
  }
  if ([cleaned containsString:@"清除确认令牌长度"]) {
    return @"清除确认令牌长度须为 4～256 个字符";
  }
  if ([cleaned containsString:@"清除确认令牌不能包含空白"] ||
      [cleaned containsString:@"清除确认令牌不能包含空格"]) {
    return @"清除确认令牌不能包含空格";
  }
  if ([cleaned containsString:@"清除确认令牌不正确"] ||
      ([cleaned.lowercaseString containsString:@"cleartoken"] &&
       ([cleaned containsString:@"不正确"] || [cleaned containsString:@"须提供正确"]))) {
    return @"清除确认令牌不正确，请核对后重试";
  }
  if ([cleaned containsString:@"请填写清除确认令牌"] ||
      [cleaned containsString:@"clearToken 不能为空"]) {
    return @"请填写清除确认令牌";
  }
  if ([cleaned containsString:@"须提供正确 clearToken"]) {
    return @"清除确认令牌不正确，请到系统加固 / 安全配置中核对后重试";
  }
  if ([cleaned containsString:@"not enrolled"]) {
    return @"本机尚未入驻，请先添加站点并完成入驻";
  }
  if ([cleaned containsString:@"ops session empty"]) {
    return @"建立运维会话失败，请刷新后重试";
  }
  if ([cleaned containsString:@"empty response"] ||
      [cleaned containsString:@"invalid JSON response"]) {
    return @"后台无有效响应，服务可能未就绪";
  }
  if ([cleaned containsString:@"unauthorized"]) {
    return @"运维会话已失效，请刷新后重试";
  }
  return cleaned;
}

@end
