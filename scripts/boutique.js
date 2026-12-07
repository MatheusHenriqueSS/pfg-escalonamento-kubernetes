import http from 'k6/http';
import { Trend, Rate } from 'k6/metrics';
const checkout = new Trend('checkout_ms');
const erros    = new Rate('erros');
const BASE  = `http://${__ENV.ALVO}`;
const PRODS = ['OLJCESPC7Z','66VCHSJNUP','1YMWWN1N4O','L9ECAV7KIM','2ZYFJ3GM2N'];
export const options = {
  discardResponseBodies: true,
  scenarios: { carga: {
    executor: 'constant-arrival-rate',        // modelo ABERTO: nao mascara a cauda
    rate: Number(__ENV.TAXA), timeUnit: '1s',
    duration: __ENV.DUR || '90s',
    preAllocatedVUs: 300, maxVUs: 3000,
  }},
};
export default function () {
  const p = PRODS[Math.floor(Math.random()*PRODS.length)];
  http.get(`${BASE}/`);
  http.get(`${BASE}/product/${p}`);
  http.post(`${BASE}/cart`, {product_id:p, quantity:'1'});
  const r = http.post(`${BASE}/cart/checkout`, {
    email:'a@b.com', street_address:'1 Rua', zip_code:'13000', city:'Campinas',
    state:'SP', country:'Brasil', credit_card_number:'4432801561520454',
    credit_card_expiration_month:'1', credit_card_expiration_year:'2030',
    credit_card_cvv:'672',
  });
  const falhou = r.status >= 400 || r.status === 0;
  checkout.add(falhou ? -1 : r.timings.duration);   // -1 marca falha: conta como violacao
  erros.add(falhou);
}
export function handleSummary(data) {
  return { '/tmp/s.json': JSON.stringify(data) };
}
