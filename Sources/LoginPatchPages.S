// Immutable pages become part of the companion's code signature.
.section __TEXT,__iris_patch,regular,pure_instructions
.p2align 14
.globl _IrisLoginOriginalPage
.private_extern _IrisLoginOriginalPage
_IrisLoginOriginalPage:
.incbin "Sources/LoginOriginalPage.bin"
.p2align 14
.globl _IrisLoginPatchedPage
.private_extern _IrisLoginPatchedPage
_IrisLoginPatchedPage:
.incbin "Sources/LoginPatchedPage.bin"
