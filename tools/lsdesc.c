#include <stdio.h>
#include <libusb.h>
int main(void){
  libusb_context *ctx; libusb_init(&ctx);
  libusb_device_handle *h = libusb_open_device_with_vid_pid(ctx,0x2304,0x021a);
  if(!h){fprintf(stderr,"open failed\n");return 1;}
  libusb_device *d = libusb_get_device(h);
  struct libusb_config_descriptor *c; libusb_get_active_config_descriptor(d,&c);
  printf("config %d, %d interfaces\n", c->bConfigurationValue, c->bNumInterfaces);
  for(int i=0;i<c->bNumInterfaces;i++){
    const struct libusb_interface *it=&c->interface[i];
    for(int a=0;a<it->num_altsetting;a++){
      const struct libusb_interface_descriptor *id=&it->altsetting[a];
      printf(" if %d alt %d class %d/%d eps %d:", id->bInterfaceNumber,id->bAlternateSetting,id->bInterfaceClass,id->bInterfaceSubClass,id->bNumEndpoints);
      for(int e=0;e<id->bNumEndpoints;e++){
        const struct libusb_endpoint_descriptor *ep=&id->endpoint[e];
        int mps=ep->wMaxPacketSize; 
        printf(" [ep %02x type %d mps %d x%d]", ep->bEndpointAddress, ep->bmAttributes&3, mps&0x7ff, ((mps>>11)&3)+1);
      }
      printf(" kernel_driver_active=%d\n", libusb_kernel_driver_active(h,id->bInterfaceNumber));
    }
  }
  unsigned char b[1];
  int r=libusb_control_transfer(h,0xC0,0,0,0x0a,b,1,1000);
  printf("chip id read r=%d id=0x%02x\n",r,b[0]);
  libusb_close(h); libusb_exit(ctx); return 0;
}
