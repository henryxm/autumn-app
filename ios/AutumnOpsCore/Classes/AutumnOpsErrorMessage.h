#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 将运维 API / 网络错误转成面向用户的中文说明（对齐 Flutter OpsErrorMessage）。
@interface AutumnOpsErrorMessage : NSObject

/// 简短主文案（适合 toast / 状态条）。
+ (NSString *)ofError:(nullable NSError *)error;

/// 从服务端原始 msg（可带尾部状态码）映射业务文案。
+ (NSString *)mapBizMessage:(nullable NSString *)msg;

@end

NS_ASSUME_NONNULL_END
