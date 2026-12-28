import { NativeEventEmitter, NativeModules, type EmitterSubscription } from 'react-native';

const native = NativeModules.TruSendModule;
const events = new NativeEventEmitter(native);

export type Options = { locale?: string; theme?: 'system' | 'light' | 'dark' };

/** A product from a card in the chat. `variantId` is passed through as is: do not validate its format. */
export type CartItem = {
  productRef: string;
  variantId: string;
  title: string;
  url: string | null;
  quantity: number;
};

let token: EmitterSubscription | undefined;
let cart: EmitterSubscription | undefined;
let links: EmitterSubscription | undefined;

/** Answers a question from native code. A handler that throws answers "no". */
const reply = (id: string, work: () => Promise<string | null>) =>
  Promise.resolve()
    .then(work)
    .catch(() => null)
    .then((value) => native.answer(id, value));

export const TruSend = {
  /** Once at app start. */
  configure: (appId: string, options: Options = {}) => native.configure(appId, options),

  /** `getToken` returns a token issued by your backend. The SDK calls it again before the token expires. */
  identify(getToken: () => Promise<string | null>) {
    token?.remove();
    token = events.addListener('TruSendToken', ({ id }: { id: string }) => reply(id, getToken));
    native.identify();
  },

  logout() {
    token?.remove();
    token = undefined;
    native.logout();
  },

  /** Opens Home over the current screen. */
  present: () => native.present(),

  setScreen: (name: string | null) => native.setScreen(name),
  setConsent: (granted: boolean) => native.setConsent(granted),
  setShopifyCart: (cartId: string | null) => native.setShopifyCart(cartId),

  unreadCount: (): Promise<number> => native.unreadCount(),
  onUnreadCountChange: (listener: (count: number) => void) => events.addListener('TruSendUnread', listener),

  /** Resolve `true` when the product is in the cart. `null` removes the "Add to cart" button. */
  setOnAddToCart(handler: ((item: CartItem) => Promise<boolean>) | null) {
    cart?.remove();
    cart = handler
      ? events.addListener('TruSendAddToCart', ({ id, url, quantity, ...item }: Record<keyof CartItem | 'id', string>) =>
          // The native side sends every field as a string, and an empty one for a missing address.
          reply(id, async () =>
            (await handler({ ...item, url: url || null, quantity: Number(quantity) })) ? 'added' : null,
          ),
        )
      : undefined;
    native.setHandlers(!!cart, !!links);
  },

  /** Resolve `true` when your app opened the link; otherwise the SDK opens the browser. */
  setOnOpenURL(handler: ((url: string) => Promise<boolean>) | null) {
    links?.remove();
    links = handler
      ? events.addListener('TruSendOpenURL', ({ id, url }: { id: string; url: string }) =>
          reply(id, async () => ((await handler(url)) ? 'opened' : null)),
        )
      : undefined;
    native.setHandlers(!!cart, !!links);
  },
};
