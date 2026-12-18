/// Actions a chat surface can offer for one message. The network client
/// remains responsible for authorization and execution.
enum MessageAction {
  reply,
  react,
  copyText,
  forwardTextToConest,
  edit,
  deleteForEveryone,
  previewImage,
  downloadFile,
}
