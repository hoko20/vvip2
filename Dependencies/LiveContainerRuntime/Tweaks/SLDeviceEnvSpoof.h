//
//  SLDeviceEnvSpoof.h
//  SLtool
//
//  按容器隔离的设备/地区/时区伪装。所有参数传 nil 或空串表示跟随真实系统。
//

#import <Foundation/Foundation.h>

void SLDeviceEnvSpoofInit(NSString *machine,
                          NSString *deviceName,
                          NSString *systemVersion,
                          NSString *languageCode,
                          NSString *regionCode,
                          NSString *timeZoneName);
