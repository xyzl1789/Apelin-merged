#pragma once
#include "../../Shared/PetControl/PetControl.h"
// 仅给测试对象强制包含：把端点发现转到测试进程当前私有目录。
// 身份读取、socket、帧校验、业务分支及镜像均使用生产实现。
bool APPetTestEndpointOpen(APPetEndpoint *endpoint, const char *directory, bool create);
#define APPetEndpointOpen APPetTestEndpointOpen
